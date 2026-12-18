-- Cold list, pagination and Workspace isolation. No Codex executable or network.
dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/runtime.lua")
local base = vim.fn.tempname()
vim.env.XDG_STATE_HOME = base .. "/state"
local roots = {}
for i = 1, 6 do
  roots[i] = base .. "/p" .. i
  vim.fn.mkdir(roots[i], "p")
end
local members = roots
package.loaded.workspace = {}
package.loaded["workspace.scope"] = { session_roots = function() return members end }
local clients, calls, response = 0, 0, nil
local client = {
  generation = function() return 1 end,
  request = function(method, params, callback)
    assert(method == "thread/list", "history opened " .. method)
    assert(not response, "parallel discovery for the same project set")
    assert(type(params.cwd) == "table" and vim.islist(params.cwd))
    local filter = vim.deepcopy(params.cwd)
    table.sort(filter)
    assert(vim.deep_equal(filter, roots), "project scope changed on a later page")
    calls = calls + 1
    response = { cursor = params.cursor, send = callback }
  end,
}
package.loaded["codex_workbench.rpc"] = { new = function() clients = clients + 1; return client end }
local threads = require("codex_workbench.threads")
local requests = require("codex_workbench.requests")
local catalog = require("codex_workbench.catalog")
threads.setup({}, function() end)
local ctx = { session = "one", root = roots[1] }
local function list()
  return catalog.items(ctx, function() return {} end)
end

local initial = #vim.api.nvim_list_bufs()
catalog.discover(ctx)
catalog.discover(ctx)
assert(clients == 1 and calls == 1 and response and not response.cursor)
assert(#list() == 0, "listing blocks on server data")
for page = 1, 12 do
  local current, batch = response, {}
  response = nil
  if page > 1 then assert(current.cursor == tostring(page)) end
  for row = 1, 100 do
    local n = (page - 1) * 100 + row
    batch[row] = { id = "thread-" .. n, name = "run-" .. n, cwd = roots[math.ceil(n / 200)], updatedAt = n }
  end
  if page == 12 then
    batch[101] = { id = "foreign", name = "private", cwd = base .. "/elsewhere" }
    batch[102] = batch[100]
  end
  current.send({ data = batch, nextCursor = page < 12 and tostring(page + 1) or nil })
end
local rows = list()
assert(#rows == 1200 and #vim.api.nvim_list_bufs() == initial)
for _, row in ipairs(rows) do
  assert(not row.buf and not threads.lookup(row.root, row.thread_id))
  assert(row.thread_id ~= "foreign")
end
catalog.discover(ctx)
assert(not response and clients == 1 and calls == 12, "cache hit repeated discovery")
-- A stale canvas cannot expand the newly selected Workspace's history.
members, ctx.session = { roots[2] }, "two"
assert(not catalog.includes(ctx, roots[1]) and catalog.includes(ctx, roots[2]))
local other = list()
assert(#other == 200)
for _, row in ipairs(other) do assert(row.root == roots[2]) end
local foreign = threads.get(roots[1], "thread-1")
requests.push(foreign, "item/fileChange/requestApproval", { turnId = "live" }, 1, client, function() end)
requests.push(foreign, "item/fileChange/requestApproval", { turnId = "live" }, 2, client, function() end)
assert(requests.count() == 2)
local pending = catalog.open_items(ctx, function() end)
assert(#pending == 1 and pending[1].pending_only and pending[1].pending and pending[1].thread_id == foreign.id)
other = list()
assert(#other == 201)
for _, row in ipairs(other) do
  if row.root ~= roots[2] then assert(row.pending_only and row.pending and row.thread_id == foreign.id) end
end
requests.invalidate(client, function() return true end)
assert(#catalog.open_items(ctx, function() end) == 0)
assert(#list() == 200)

members, ctx.session = roots, "one"
local now = vim.uv.now
vim.uv.now = function() return now() + 61000 end
catalog.discover(ctx)
assert(response and not response.cursor and #list() == 1200, "expired cache vanished while refreshing")
response.send({ data = { { id = "fresh", name = "fresh", cwd = roots[1] } } })
vim.uv.now = now
assert(#list() == 1 and list()[1].thread_id == "fresh")
assert(clients == 1 and calls == 13 and #vim.api.nvim_list_bufs() == initial)
vim.fn.delete(base, "rf")
print("PASS: catalog")
