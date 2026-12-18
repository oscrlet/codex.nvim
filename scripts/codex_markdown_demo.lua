-- Local preview. No thread registration, filesystem snapshot or App Server.
local api = vim.api
local document = require("codex_workbench.document")
local buf = api.nvim_create_buf(false, true)
vim.b[buf].codex_document_format = "markdown-callouts"
vim.bo[buf].buftype = "acwrite"
vim.bo[buf].bufhidden = "wipe"
api.nvim_buf_set_lines(buf, 0, -1, false, { "> [!CODEX-DRAFT] Draft", "", "Local preview only. Close with :q." })
vim.bo[buf].modified = false
api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = function()
  vim.notify("Preview only. Nothing was sent or saved.")
end })
local answer = { id = "answer", role = "Codex", text = [=[
## Restore the workspace

Keep the **active window** and `session.lua` in sync.

- [x] Save drafts
- [ ] Restore the selection

> Only restore visible windows.

```lua
local focus = state.window
```

| View | Action |
| --- | --- |
| Chat | Restore |
| File | Keep edits |

### Next steps

Check]=] }
local t = { contexts = {}, document = { seen = {} }, messages = {
  { id = "question", role = "你", text = "Which state should survive?" }, answer,
} }
document.render(t, buf, {})
vim.cmd("botright split")
api.nvim_win_set_buf(0, buf)
vim.cmd("wincmd _")
vim.bo[buf].filetype = "markdown"
pcall(vim.treesitter.start, buf, "markdown")
api.nvim_win_set_cursor(0, { 1, 0 })
local parts = { " the", " restored", " window", " and", " focus.", "\n\n", "```lua\n", "assert", "(focus", ".valid)", "\n```" }
local function append(i)
  if not api.nvim_buf_is_loaded(buf) or not parts[i] then return end
  answer.text = answer.text .. parts[i]
  document.render(t, buf, {})
  vim.defer_fn(function() append(i + 1) end, 340)
end
vim.defer_fn(function() append(1) end, 800)
