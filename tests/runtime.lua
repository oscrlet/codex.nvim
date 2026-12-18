vim.env.XDG_STATE_HOME = vim.fn.tempname() .. "/state"
-- The test checkout can be relocated independently of both dependencies and config.
local plugin = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.runtimepath:prepend(plugin)
local adapter = vim.env.NVIM_PLUGIN_DEV_AGENT_CODEX
if not adapter and #vim.api.nvim_get_runtime_file("lua/agent_codex/rpc.lua", false) == 0 then
  adapter = vim.fs.joinpath(vim.env.NVIM_PLUGIN_DEV_PATH or vim.fs.dirname(plugin), "agent-codex.nvim")
end
if adapter then
  assert(vim.fn.filereadable(adapter .. "/lua/agent_codex/rpc.lua") == 1,
    "Set NVIM_PLUGIN_DEV_AGENT_CODEX to an agent-codex.nvim checkout with the stdio transport")
  vim.opt.runtimepath:prepend(adapter)
end
