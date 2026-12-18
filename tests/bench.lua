-- Synchronous chat.flush cost only. No terminal frontend, Workbench or Markdown renderer.
dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/runtime.lua")
vim.env.XDG_STATE_HOME = vim.fn.tempname()
local chat = require("codex_workbench.chat")
local activity = require("codex_workbench.activity")
local api = vim.api
package.loaded["workbench.documents"] = { register = function() end, observe = function() end }
chat.setup(api.nvim_create_augroup("Bench", {}), { inline_activity = true, document_format = "markdown-callouts" })

local function measure(count)
  local t = {
    root = vim.env.XDG_STATE_HOME, id = tostring(count), loaded = true, meta = { name = "bench" },
    turns = {}, messages = {}, contexts = {}, busy = true, turn_id = tostring(count),
  }
  local answer = string.rep("检查了 workspace 和对话 buffer 的行为。\n", 12) .. "已验证。"
  for i = 1, count do
    local id = tostring(i)
    t.turns[i] = id
    activity.turn(t, { id = id, status = i == count and "inProgress" or "completed" })
    t.messages[2 * i - 1] = { id = "u" .. id, role = "你", turn_id = id, text = "请定位这一轮的改动。" }
    t.messages[2 * i] = { id = "a" .. id, role = "Codex", turn_id = id, text = answer }
  end
  assert(chat.open(t, api.nvim_get_current_win()))
  local samples = {}
  for i = 1, 35 do
    local msg = t.messages[#t.messages]
    msg.text = msg.text .. "x"
    local start = vim.uv.hrtime()
    chat.flush(t)
    local elapsed = (vim.uv.hrtime() - start) / 1e6
    assert(not t.context_dirty)
    if i > 5 then samples[#samples + 1] = elapsed end
  end
  table.sort(samples)
  print(("%4d turns  %5d lines   p50 %.2f ms   p95 %.2f ms"):format(count, api.nvim_buf_line_count(t.transcript),
    (samples[15] + samples[16]) / 2, samples[29]))
  api.nvim_buf_delete(t.transcript, { force = true })
end

for _, count in ipairs({ 20, 100, 300, 1000, 3000 }) do measure(count) end
