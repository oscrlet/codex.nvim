-- :runtime scripts/codex_question_demo.lua
-- Use the normal request decoder and picker with a private queue. No thread,
-- transport or answer from the running workbench is accessed or replaced.
local path = vim.api.nvim_get_runtime_file("lua/codex_workbench/requests.lua", false)[1]
assert(path, "Start the Codex integration profile first")
local requests = dofile(path)
requests.setup(require("integrations.picker").answer_input)
local question = {
  title = "当你在多个 Workspace 之间切换，一边阅读源码，一边跟进多个 Codex 会话的进度时，"
    .. "如果某个后台任务刚刚完成，另一个任务正在等待你确认操作，你希望 Neovim 怎样提醒你，"
    .. "才能既看清任务来自哪个项目，又不打断当前的编辑？",
  options = {
    "在状态栏显示全局待办数量，左侧栏用图标区分已完成和等待确认的任务。需要处理时，我再通过 Router 查看详情。",
    "在当前窗口短暂显示项目名、会话标题和需要确认的操作，提示消失后保留待办标记，光标始终留在正在编辑的源码里。",
    "只在我主动打开左侧栏或切回对应 Workspace 时显示提醒，并按等待时间排序，让我先处理搁置最久的请求。",
  },
}
requests.message({ root = "Demo", id = "offline" }, {
  id = "preview", delivery = "async", questions = { question },
}, "local", { generation = function() return 1 end }, function() end, function(_, finish)
  finish(true)
  vim.notify("Local preview complete. No answer sent.")
end)
requests.open()
