-- nvim --headless -u NONE -i NONE -l tests/slash_services.lua
-- No browser, subprocess, user config or network. Inject only protocol replies.
dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/runtime.lua")
local commands, pending = {}, nil
for _, name in ipairs({ "services", "extensions" }) do
  for _, entry in ipairs(require("codex_workbench.slash." .. name)) do commands[entry.label] = entry.run end
end
local function clean(value)
  assert(not vim.inspect(value):find("SECRET", 1, true), "credential escaped to UI")
end
vim.notify = clean
local function reply(method, result, err)
  local call = assert(pending, "缺少请求 " .. method)
  pending = nil
  assert(call.method == method, call.method .. " != " .. method)
  call.callback(result, err)
  return call.params
end

local t = { root = "/project", id = "thread-a", meta = { cwd = "/project/subdir" } }
local function run(command, decisions, confirmed, input)
  assert(not pending, "previous request still pending")
  local c = { thread = t }
  c.current = function() return not c.stale end
  c.done = function() assert(not c.error and not c.done_once); c.done_once = true end
  c.fail = function(reason) clean(reason); assert(not c.done_once); c.error = reason end
  c.native = function(name, detail) assert(name == "/approve"); c.fail(detail) end
  c.replace = function(value) c.replaced = value end
  c.request = function(method, params, callback)
    assert(not pending)
    pending = { method = method, params = params, callback = callback }
  end
  c.report = function(title, lines) clean(lines); c.lines = table.concat(lines, "\n"); c.done() end
  c.select = function(items, opts, choose)
    clean(items)
    clean(opts.prompt)
    c.items = items
    local index = table.remove(decisions or {}, 1)
    if index then choose(assert(items[index], command), index) end
  end
  c.confirm = function(prompt, callback) clean(prompt); c.prompt = prompt; if confirmed then callback() end end
  c.input = function(_, callback) if input then callback(input) end end
  c.ensure = function(callback) callback(c.thread) end
  local name, arg = command:match("^(%S+)%s*(.*)$")
  commands[name](c, arg)
  return c
end

local config = { config = { model = "model-A", features = { memories = false }, model_providers = { x = { api_key = "SECRET" } } },
  layers = { { name = { type = "user", profile = vim.NIL }, version = "version-A", config = "SECRET" } } }
local function wrote(c, key)
  assert(c.prompt and not c.done_once)
  local p = reply("config/value/write", { status = "ok" })
  assert(c.done_once and p.keyPath == key and p.expectedVersion == "version-A")
  return p
end

local c = run("/config", { 1 })
assert(reply("config/read", config).cwd == t.meta.cwd and c.lines:find("model%-A"))
c = run("/config", { 2, 1 }, true)
reply("config/read", config)
assert(wrote(c, "model_verbosity").value == "low")
c = run("/experimental", { 1 }, true)
reply("experimentalFeature/list", { data = { { stage = "removed" } }, nextCursor = "p" })
assert(reply("experimentalFeature/list", { data = { { stage = "beta", name = "beta_x", enabled = true } } }).cursor == "p")
reply("config/read", config)
assert(wrote(c, "features.beta_x").value == false)
c = run("/memories", { 2, 1 }, true)
reply("config/read", config)
assert(wrote(c, "features.memories").value)
c = run("/memories", { 7 }, true)
reply("config/read", config)
assert(reply("thread/memoryMode/set", {}).mode == "disabled" and c.done_once)
c = run("/memories", { 5 })
reply("config/read", config)
reply("thread/memory/read", { summary = "a\nb" })
assert(c.lines == "a\nb")

local profiles = { data = { { id = ":read-only", allowed = true }, { id = ":danger-full-access", allowed = false } } }
c = run("/permissions", { 2 }, true)
reply("permissionProfile/list", profiles)
assert(c.error and not pending)
c = run("/permissions", { 1 })
reply("permissionProfile/list", profiles)
assert(c.prompt and not pending and not c.done_once)
c = run("/permissions", { 1 }, true)
reply("permissionProfile/list", profiles)
local perm = reply("thread/settings/update", {})
assert(c.done_once and perm.permissions == ":read-only" and perm.threadId == t.id)
assert(run("/approve").error and not pending)

local skills = { data = { { skills = { { name = "build", enabled = true, path = "/x/SKILL.md" } } } } }
c = run("/skills", { 1, 1 })
assert(reply("skills/list", skills).cwds[1] == t.meta.cwd)
assert(c.replaced == "$build " and not pending)
c = run("/skills", { 1, 3 }, true)
reply("skills/list", skills)
assert(reply("skills/config/write", { effectiveEnabled = false }).path == "/x/SKILL.md" and c.done_once)
c = run("/hooks", { 1, 2 }, true)
local key = "/x/hooks.json:stop:0"
reply("hooks/list", { data = { { hooks = { { key = key, command = "SECRET", enabled = true } } } } })
reply("config/read", config)
local hook = wrote(c, "hooks")
assert(hook.mergeStrategy == "upsert" and vim.deep_equal(hook.value.state[key], { enabled = false }))

c = run("/mcp verbose")
local params = reply("mcpServerStatus/list", { data = { { name = "test", httpUrl = "SECRET", toolsError = "SECRET",
  tools = { code = { description = "tool one", inputSchema = "SECRET" } } } }, nextCursor = vim.NIL })
assert(params.detail == "full" and params.threadId == t.id and c.lines:find("tool one"))
c = run("/mcp")
reply("mcpServerStatus/list", { data = {}, nextCursor = "a" })
reply("mcpServerStatus/list", { data = {}, nextCursor = "a" })
assert(c.error)
assert(run("/mcp login dev --env bad").error)
local browser
vim.ui.open = function(url) browser = url; return {} end
c = run("/mcp login dev --environment local", nil, true)
local url = "https://example.invalid/login?token=SECRET"
local login = reply("mcpServer/oauth/login", { authorizationUrl = url })
assert(c.done_once and browser == url and login.name == "dev" and login.environmentId == "local" and login.threadId == t.id)
c = run("/mcp login dev", nil, true)
reply("mcpServer/oauth/login", { authorizationUrl = "file:///SECRET" })
assert(c.error and browser == url)

local plugin = { name = "p", installed = false, availability = "AVAILABLE", installPolicy = "AVAILABLE" }
c = run("/plugins", { 1, 2 }, true)
reply("plugin/list", { marketplaces = { { name = "remote", plugins = { plugin }, path = vim.NIL } } })
assert(reply("plugin/install", { appsNeedingAuth = {} }).remoteMarketplaceName == "remote" and c.done_once)
c = run("/import", { 1, 1 }, true)
local selected = { itemType = "CONFIG", cwd = t.meta.cwd, details = { content = "SECRET" } }
assert(not reply("externalAgentConfig/detect", { items = { { itemType = "HOOKS", cwd = vim.NIL }, selected } }).includeHome)
assert(vim.deep_equal(reply("externalAgentConfig/import", { importId = "x" }).migrationItems, { selected }) and c.done_once)

c = run("/rc", { 2 }, true)
reply("remoteControl/status/read", { status = "disabled", installationId = "SECRET" })
assert(reply("remoteControl/enable", { status = "connecting" }).ephemeral and c.done_once)
assert(not run("/logout").done_once and not pending)
c = run("/logout", nil, true)
reply("account/logout", nil, "SECRET")
assert(c.error and not c.done_once)
c = run("/logout", nil, true)
c.stale = true
reply("account/logout", {})
assert(c.done_once, "a confirmed write should still acknowledge the original draft")
t.warnings = { "ok", "api_key=SECRET" }
assert(run("/warnings").lines:find("ok"))
c = run("/feedback", { 2 }, false, "example")
assert(not c.done_once and c.prompt and not pending)
c = run("/feedback", { 2 }, true, "example")
assert(not reply("feedback/upload", { threadId = t.id }).includeLogs and c.done_once)
local path = vim.fn.tempname() .. ".zip"
c = run("/feedback", { 1 }, true, path)
assert(reply("feedback/save", { savedPath = path }).savePath == path and c.done_once)
c = run("/permissions", { 1 }, true)
c.stale = true
reply("permissionProfile/list", profiles)
assert(not pending and not c.done_once and not c.prompt)
print("slash services · 14 commands, scopes, cancellations, redaction and stale replies OK")
