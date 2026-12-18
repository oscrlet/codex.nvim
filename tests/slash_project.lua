-- nvim --headless -u NONE -i NONE -l tests/slash_project.lua
local api = vim.api
local plugin = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
dofile(plugin .. "/tests/runtime.lua")
local tmp = assert(vim.uv.fs_mkdtemp(vim.fn.tempname() .. "XXXXXX"))
local root, other, target = tmp .. "/source", tmp .. "/other", tmp .. "/tree A"
vim.env.XDG_STATE_HOME = tmp .. "/state"
vim.env.GIT_CONFIG_GLOBAL, vim.env.GIT_CONFIG_NOSYSTEM = "/dev/null", "1"
vim.fn.mkdir(root)
vim.fn.mkdir(other)
local function git(...)
  local r = vim.system(vim.list_extend({ "git", "-C", root }, { ... })):wait()
  assert(r.code == 0, r.stderr)
  return vim.trim(r.stdout)
end
git("init", "-q")
-- An empty fixture repository needs a HEAD before Git can create detached worktrees.
git("-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-qm", "fixture")
local tab, registry = {}, {}
package.loaded["workspace.project"] = {
  find_by_root = function(path) return registry[path] end,
  register = function(opts)
    registry[opts.path] = { root = opts.path, id = opts.path }
    return registry[opts.path]
  end,
}
package.loaded["workspace.tab"] = {
  add_project = function(_, id) assert(registry[id]) end,
  switch_active = function(id) tab.active_project_id = id end,
  current = function() return tab end,
}
package.loaded["workspace.session"] = {
  projects = function() return {} end,
  current = function() return "test" end,
}
package.loaded["workbench.documents"] = { buffer_items = function() return {} end }
local calls = {}
package.loaded["codex_workbench.rpc"] = { new = function(opts)
  return { request = function(method, params, reply)
    calls[#calls + 1] = { root = opts.cwd, method = method, params = params, reply = reply }
  end }
end }
local threads = require("codex_workbench.threads")
threads.setup({}, function() end)
local t = threads.get(root, "parent")
t.loaded, t.meta.cwd = true, root
t.transcript = api.nvim_create_buf(true, true)
vim.bo[t.transcript].buftype = "acwrite"
api.nvim_set_current_buf(t.transcript)
local commands = require("codex_workbench.commands")
local function run(line, index)
  local r = {}
  vim.notify = function(message) r.notice = message end
  vim.ui.select = function(items, opts, cb)
    r.labels = vim.tbl_map(opts.format_item or function(x) return x end, items)
    cb(index and items[index], index)
  end
  commands.run(t, line, {
    new_project = function(path) r.draft = path; return true end,
    activate = function(path, id) r.path, r.id = path, id; return true end,
  }, function() r.done = true end, function() return not r.stale end)
  return r
end
local function wait(fn)
  assert(vim.wait(4000, fn, 10), "timeout")
end
local pwd = run("/pwd")
assert(pwd.done)
assert(table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find(root, 1, true))
vim.cmd.close()
assert(run("/cd ../unavailable").notice)
local cancelled = run("/cd ../other", 1)
vim.wait(20)
assert(not cancelled.done and not tab.active_project_id and not registry[other])
local cd = run("/cd ../other", 2)
wait(function() return cd.done end)
assert(cd.draft == other and tab.active_project_id == other and t.root == root and t.meta.cwd == root)
local outside = run("/worktree ../other", 1)
wait(function() return outside.notice end)
assert(not outside.done)
local stale = run("/worktree " .. target, 1)
stale.stale = true
vim.wait(40)
assert(not stale.done and vim.fn.isdirectory(target) == 0)
local create = run("/worktree " .. target, 1)
wait(function() return create.done end)
assert(create.draft == target and tab.active_project_id == target and git("worktree", "list"):find(target, 1, true))
local list = run("/worktree")
wait(function() return list.labels end)
assert(#list.labels == 3 and table.concat(list.labels):find(target, 1, true) and not list.done)
local branch = run("/worktree " .. target, 2)
wait(function() return #calls == 1 end)
local call = table.remove(calls, 1)
assert(call.root == target and call.method == "thread/fork" and call.params.cwd == target)
assert(call.params.threadId == t.id and call.params.deferGoalContinuation and not branch.done)
call.reply({ thread = { id = "wrong", cwd = other, forkedFromId = t.id } })
assert(branch.notice and not branch.done and not t.session_mutation)
branch = run("/worktree " .. target, 2)
wait(function() return #calls == 1 end)
branch.stale = true
table.remove(calls, 1).reply({ thread = { id = "background", cwd = target, forkedFromId = t.id } })
assert(branch.done and not branch.path and branch.notice:find("/resume background", 1, true))
branch = run("/worktree " .. target, 2)
wait(function() return #calls == 1 end)
table.remove(calls, 1).reply({ thread = { id = "child", cwd = target, forkedFromId = t.id } })
assert(branch.done and branch.path == target and branch.id == "child" and t.root == root)
for _, flag in ipairs({ "busy", "pending_label", "storage_error" }) do
  t[flag] = true
  assert(run("/exit").notice and api.nvim_get_current_buf() == t.transcript)
  t[flag] = nil
end
vim.bo[t.transcript].modified = true
assert(not run("/exit").done)
vim.bo[t.transcript].modified = false
assert(run("/exit").done)
assert(api.nvim_buf_is_loaded(t.transcript) and not vim.bo[t.transcript].buflisted and api.nvim_get_current_buf() ~= t.transcript)
assert(#calls == 0)
vim.fn.delete(tmp, "rf")
print("PASS: slash project")
