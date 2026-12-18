# Codex Workbench for Neovim

0.3.0 · 通过 [agent-codex.nvim](https://github.com/oscrlet/agent-codex.nvim) 提供的 stdio 传输连接 Codex。完整界面需要 Workspace、Workbench、Router 和 Volt Picker。

```lua
{
  "oscrlet/codex.nvim",
  dependencies = {
    "oscrlet/agent-codex.nvim", "oscrlet/workspace.nvim", "oscrlet/workbench.nvim",
    "oscrlet/router.nvim", "oscrlet/volt-picker.nvim",
  },
  config = function() require("codex_workbench").setup({}) end,
}
```

配置仓的 [装配入口](https://gitee.com/oscrlet/nvim_dot/blob/main/lua/plugins/codex_workbench.lua) 提供完整的主题、来源和键位。独立测试可在仓库根目录执行 `nvim --headless -u NONE -i NONE -l tests/smoke.lua`，默认从同级目录加载 `agent-codex.nvim`，也可以设置 `NVIM_PLUGIN_DEV_AGENT_CODEX` 指向其检出路径。测试仅使用本地样本。

通过 Codex App Server 将项目线程、草稿和本轮补丁接入 Workspace、Workbench 与 Router。插件位于独立目录，按项目启动 stdio 连接并沿用本机 Codex 的账户、模型和权限配置。本地草稿按需创建真实线程，例如发送首条消息、应用初始上下文或设置目标。

在项目目录运行下方命令，进入独立配置。默认沿用现有主题和 Workbench 高亮。可选夜墨使用第二条命令。

```bash
~/workspace/nvim-codex-integration/run-nvim +CodexNew
NVIM_CODEX_THEME=night ~/workspace/nvim-codex-integration/run-nvim +CodexNew
```

### 独立启动配置

```bash
NVIM_AGENT_ENABLED=0 ~/workspace/nvim-codex-integration/run-nvim
NVIM_CODEX_BIN="/absolute/path/to/codex" ~/workspace/nvim-codex-integration/run-nvim +CodexNew
```

第一条用于检查不启用 Agent 的工作台，第二条显式选择程序。默认集成环境会加载独立的 `agent-codex.nvim`。手工部署时用 `NVIM_PLUGIN_DEV_AGENT_CODEX` 指向该仓的绝对路径。主连接、原生 CLI 与 daemon 共用选定程序和显式代理环境，模型覆盖只传入 App Server。找不到指定程序时取消启动。默认沿用系统代理，不强制任何本机端口。

[agent.nvim](https://github.com/oscrlet/agent.nvim) 可在最小环境中使用同一适配器单独运行。工作台保留已有会话管理、历史、命令和编辑路径，两个入口共用传输和轮次请求实现。请勿同时用两个入口发送同一条消息。

| 入口 | 动作 |
| --- | --- |
| 〈Space〉ac、:CodexChat | 打开来源线程。普通源码窗口回到本项目最近使用的线程 |
| 〈Space〉at、`:CodexTurns` | 搜索当前会话的轮次。用 `Alt-s` 选择 `All history` |
| 〈Space〉ar、:CodexResume | 在 Router 中选择项目历史线程 |
| `/resume` | 选择历史线程，支持按标题、完整 ID、Workspace 范围、归档、排序和预览筛选 |
| `/rename [标题]` | 重命名当前线程。未首发时先记本地名称，创建线程后同步 |
| :CodexNew、/new | 打开新线程草稿 |
| 〈Space〉as | 将光标位置或 Visual 选区加入来源草稿，包含尚未写盘的选区内容 |
| 〈Space〉ah、:CodexHunks、/changes | 在 Router 中查看本轮 hunks |
| :CodexHunkTree | 打开右侧 Git Status 的 Hunks 树 |
| 〈Space〉bb、:CodexDocuments | 开关左栏，查看已打开文档和待办 |
| 〈Space〉e | 开关右栏，按 `0` 选 Explorer、Git Status 或 Git Status 下的 Hunks |
| 〈Space〉fb、:CodexDocumentSearch | 在 Router 搜索当前 Workspace 的文档、历史对话和隐藏草稿 |
| 〈Space〉ap、`:CodexPending`、`:CodexPending!` | 在 Volt 里处理审批、单题或多题。加 `!` 查看全文。列表里按 Esc 取消，自填时在普通模式按 q 取消 |
| 对话 `Space ab` | 到本轮第一条消息。位于草稿时回到最新一轮 |
| 对话 `Space i` / `Space k` | 上一轮 / 下一轮。末轮向后到草稿。用 `Ctrl-o` 返回 |
| 轮首或折叠摘要 `<` / `>` | 收起 / 展开。重复按同一方向保持当前状态 |
| 对话 `za` / `zo` / `zc` | 切换、展开、收起当前轮 |
| 对话 `zM` / `zR` | 收起或展开所有可折叠的历史轮次 |
| 对话 `G`、`A` | 用 Neovim 原生操作到末尾并编辑草稿 |
| 手动 `:w` / `:write`、配置已有的普通模式 `Ctrl-S` | 保存本地快照并执行命令或发送末尾草稿。Enter 用于确认补全或换行 |
| `:wall`、`:wq`、`:update` | 保存本地文档，保留草稿 |
| `:edit!` | 从上次保存的本地快照重新读取文档 |
| `:CodexApplyContext` | 预览并确认历史修改，在原线程应用。草稿留待单独发送 |
| `:CodexAttachments` | 检查、跳转或移除附件，追加 `!` 清空 |
| `gf`、`gF`、`:CodexOpenReference` | 在对话里定位项目内的源码链接，优先复用现有窗口。普通路径保留原生跳转 |
| `:CodexRetryDraft` | 将最近生成失败的消息重填草稿 |
| `/model` | 用现有 `vim.ui.select` 选择账户可用模型和推理强度。已有线程继续使用原 thread ID |
| `/model <模型> [--reasoning=<等级>]` | 直接指定模型和可选推理强度。已选模型时可用 `/model --reasoning=<等级>` |
| `/statusline` | 切换模型、推理强度、上下文用量、待办、短 ID、周剩余、累计 Token 和其他运行任务数，或恢复默认。仅本次 Neovim 生效 |
| `/status`、`/help` | 刷新额度，查看已用比例、重置时间和 Token 明细，或查看已接入的命令 |
| /goal、/goal <目标> | 查看或设置线程目标 |
| `/goal edit`、`/goal pause`、`/goal resume`、`/goal clear` | 编辑、暂停、继续或清除目标 |
| `/ps`、`/stop` | 查看后台终端，确认后清理当前线程的全部后台终端 |
| `/interrupt` | 中断当前轮并撤销排队，保留文稿 |

**[完整命令表与范围](../../nvim-tests/codex/docs/S22.md)**　输入 `/` 补全，`/help` 查看分组，`/help rename` 只看一项。命令须独占一行。发送以斜杠开头的正文请用 `//`。未识别或多行命令留在草稿。原生 CLI 的语音交互、TUI 和宠物入口需要确认后切到独立终端。一次性重试自动审查拒绝的操作需要原始审查事件，当前无法在本端执行。

**界面语言**　集成版的侧栏、状态栏、角色标记、命令说明、活动、审批和提示使用英文。原始对话、草稿、名称、源码、问题、选项及工具输出保留原文。旧版快照在打开时按原格式解析，只有界面生成的标记转换为英文。加载本身不会写回文件。

**回答问题**　点击左栏条目右端的铃铛处理该对话的请求。点击底栏待办数查看本实例的全部请求。普通模式按 `Space ap` 打开。也可以按 `Space fe` 进入 Router 的 Everything，搜索 `pending` 或 `CodexPending`，选择 `CodexPending`。按上下键和 Enter 选择，允许补充文本时选 `Custom answer`。接到问题不会切走正在编辑的源码。多个问题依次作答，答完一起发回来源线程。轮次结束或连接断开后过期。

**[自填与自由回答](../../nvim-tests/codex/docs/S04.md#自填回答的输入区)**　选中 `Custom answer` 后左栏原位进入插入模式，题号和预览位置保持不变。收起预览后自填沿用全宽。没有预设选项时，宽屏直接打开回答区，窄屏先读题。回复只包含输入的正文。

| 操作 | 按键 |
| --- | --- |
| 插入换行、返回普通模式 | Enter、Esc |
| 确认当前答案 | 插入或普通模式按 `Ctrl-S`，也可在普通模式执行 `:w` 或 `:write` |
| 展开或收起题干预览 | `Ctrl-P`，窄屏直接进入阅读 |
| 聚焦右侧预览、返回原光标 | `Ctrl-N` 聚焦，Esc 返回 |
| 放弃当前输入并关闭 | 普通模式按 `q`。待办和之前已确认的答案保留 |

长回答自动折行。空白答案留在编辑区。`:wall` 和 `:update` 不会提交。回答区是临时 buffer，取消或请求过期时，当前未确认的文字不会保存到会话草稿。原生重命名及路径输入保持原有行为。

**[查看待办详情](../../nvim-tests/codex/docs/S04.md#长问题和选项的呈现)**　顶部沿用 Router 分栏导航，左侧显示当前步骤与题号，右侧显示预览类型与项目。题干和当前选项的完整内容在预览中阅读。列表只列编号与选项名，可搜索说明里的词。选择框宽高跟随 Router，切换自填时沿用预览的位置和比例。左侧按键提示默认隐藏。`Ctrl-B` 依次切换精简、展开和隐藏，空间不足时跳过展开状态。

| 终端宽度 | 查看全文 | 确认 |
| --- | --- | --- |
| 90 列及以上 | 所有题目默认并排。上方保留题干，下方跟随选择更新。`Ctrl-E` 调整选答分栏比例，`Ctrl-P` 切换预览，`Ctrl-N` 聚焦后用方向键或翻页键阅读 | Esc 从预览返回，列表中按 Enter 选择 |
| 少于 90 列 | 新题先打开只读预览。回到列表或回答区后用 `Ctrl-P` 重读。选中自填直接进入编辑 | Esc 从预览返回列表或输入区 |

预览中的 Enter 不会批准操作。列表里按 Esc 保留待办和已答部分。`:CodexPending!` 单独打开全部待办原文。

对话是列入缓冲区列表的可编辑 Markdown `acwrite` 文档。角色行与正文之间留一空行。用户、Codex 和草稿段可直接编辑和撤销。删除历史段时可连同角色行删除，末尾保留草稿标记作为发送边界。

**轮次搜索**　在对话或有来源的源码窗口按 `Space at`，也可在 Everything 搜 `CodexTurns`。默认最近轮在前，预选光标所在轮。输入 `#101` 定位轮首，普通文本查问题与回答，问题标题支持模糊匹配。确认正文命中会跳到相应文字并展开目标轮。当前文档以本地改写为准，折叠不影响查找，未发送草稿和工具输出不进入结果。保留原生 `/`、`n`、`N`。

**跨会话**　在 Router 内按 `Alt-s` 选择 `All history`，保留关键词。空查询列出最近 50 个会话标题，回车可只读浏览该会话并按轮号查找。输入文字时搜索当前账户可访问的普通和归档历史，按轮次合并。服务端未给轮号时显示轮次 ID 末八位。`Ctrl-o` 返回上一层，`Ctrl-c` 直接关闭。新一次搜索默认回到当前会话。

预览不会接管线程。确认后复用现有窗口或切换项目。跨 Workspace 时可选择保存当前布局再切换，或者确认在新标签页打开。归档和被其他客户端占用的结果保留只读。显示 `Partial results` 时部分历史未能检索，修改查询或重新打开即可重试。

**轮次阅读**　首次打开时，最近三轮展开，较早的完整轮次按首条问题折成一行。展开后的轮号显示在第一条角色标记后。运行中的轮次与草稿保持可读。不同分屏独立折叠，Workspace 按轮次 ID 保存每个可见窗口的选择。折叠摘要和轮号只用于显示。原生 `/` 可以查找被折叠的内容。在折叠行按 `dd` 会删除整折，可按 `u` 撤销。普通模式在轮次首行按 `<` 收起，摘要行按 `>` 展开。正文里可用 `zc` 收起所在轮。正文和草稿中的 `>>`、`<<`、`>ip` 以及 Visual 模式仍按原生规则缩进。

集成配置默认使用单行 Callout，设置 `NVIM_CODEX_ROLE_CALLOUTS=0` 可回到标题模式。角色源行使用 `> [!CODEX-USER] You`、`> [!CODEX-ASSISTANT] Codex` 和 `> [!CODEX-DRAFT] Draft`。在 Everforest 中，You 为浅青、Codex 为亮紫、Draft 为浅绿。

普通 Markdown 与对话共用[阅读样式](../../nvim-tests/codex/docs/markdown-study-v3.html)。六级标题前缀逐级加长，上下间距使用虚拟行。在插入模式编辑标题时显示原文。代码块右侧显示语言名，diff 和活动补丁共用增删色。预览按窗口列宽软折行，英文单词和路径可能跨显示行。复制、保存与发送保留原文。使用 `:runtime scripts/codex_markdown_demo.lua` 本地体验流式追加，按 `:q` 关闭。

在 Neovim 0.12 的 Callout 对话中，达到 2,000 行时，Tree-sitter 按可见区域附近的完整消息解析。全文仍在当前 buffer 中。若遇到语法显示异常，可用 `NVIM_CODEX_MD_REGIONS=0 ~/workspace/nvim-codex-integration/run-nvim` 回到整份文档异步解析。对话由集成层调度刷新，`:RenderMarkdown buf_toggle` 仅对插件自动挂载的普通文档生效。

`NVIM_CODEX_ROLE_TAGS=1` 启用角色标签实验。源文档使用独占一行的 `#codex/user`、`#codex/assistant`、`#codex/draft` 等标签，阅读时显示为短角色标签，编辑角色行时显示原文。集成配置显式启用标签时优先使用标签。代码围栏和行内的同名标签属于正文。标题、标签和 Callout 可以读取彼此的快照，保留线程身份、历史和草稿。

集成配置默认启用行内轮次状态，设置 `NVIM_CODEX_INLINE_ACTIVITY=0` 可关闭。运行时简短工作记录与回复交错，含命令、探查、短补丁及服务端报告的子任务。完成后折叠为一行。当前轮次状态显示在草稿下方、buffer 最后一行，结束时更新为结果、耗时和探查、命令、文件改动的摘要。开始下一轮时，历史摘要回到对应轮次末尾。运行与完成提示沿用主题的注释色，审批、待确认和失败使用对应的状态色。状态随正文滚动，保存、导出和发送使用可编辑的 Markdown 源文档。恢复线程时从 App Server 的轮次历史重建摘要。

在草稿区按 `K` 查看当前活动，在历史消息里按 `K` 查看对应轮次。第一次打开无边框浮窗，焦点留在对话。再按 `K` 在下方展开只读分屏。也可用 `:CodexActivity` 聚焦已有浮窗，或用 `:CodexActivity!` 直接进入分屏。在详情窗口内按 `q` 或 `Esc` 关闭。

两个窗口共用 Workbench 标题带，左侧显示轮次，右侧按宽度提示操作。成功动作汇总一次，执行中、失败和非零退出码逐项显示。分屏显示命令输出和局部补丁，支持原生搜索与复制。每条命令保留最近 64 KiB 输出。用 `gf` 从带位置的读取记录、文件路径或补丁行跳转到源码，完整差异仍在 Hunks 和 Diffview 中审阅。

左栏标题显示当前 Workspace 名，未命名时显示 Documents。按项目分组展示已打开的文件、终端与对话。切到其他 buffer 后，仍在缓冲区列表的文档会保留。已有对话的待办并入条目右端。折叠项目后点击项目行的铃铛可处理该项目的待办。其他 Workspace 只显示本实例收到的待办。字体不支持铃铛时可设置 `vim.g.have_nerd_font = false` 改用 `?`。

对话左端的 `◌` 表示工作中，`✦` 表示有结果待核查，`✧` 表示静默。选中轨道只表示当前位置。阅读、保存、切换窗口或答复问题都保留待核查记录。把光标放在对应消息上按 `K`，点击 `Mark reviewed`。也可再按一次 `K` 进入分屏，移到该行按 Enter。一次只确认这一轮。操作只更新本地标记，不会批准命令或发送消息。

草稿区的 `K` 优先展开运行中的轮次。空闲时可逐个确认未核查结果。最近一轮失败或中断且较早结果仍有正文时，草稿区优先查看异常，较早结果从对应正文进入。命名 Workspace 会保存未核查的轮次 ID，未命名时只保留在内存中。

**侧栏操作**

| 操作 | 左栏 Documents | 右栏 Tools |
| --- | --- | --- |
| 打开或隐藏，在源码中也有效 | `Space bb` | `Space e` |
| 焦点移向左侧或右侧窗口 | `Ctrl-j` / `Ctrl-l` | 同左 |
| 向外收窄、向内展开 | `<` / `>` | `>` / `<` |
| 上下选择 | `i` / `k` | 同左 |
| 折叠、展开树节点 | 项目行用 `j` / `l` | Explorer 目录和 Hunks 文件行用 `j` / `l` |
| 打开或确认 | 回车 | 回车 |
| 展开状态下搜索、取消搜索 | `/`、`Esc` | 同左 |
| 在列表隐藏侧栏 | `q` 或 `Esc` | 同左 |
| 栏内专用操作 | `Alt-Delete` 关闭所选文档 | `0` 选择工具和视图 |

方向键也可用。单击左栏项目行切换折叠状态，双击文档打开。点击两侧标题箭头可调整宽度。Explorer 的 `d` 仍是删除文件操作。测试摘要 `Space xs` 使用独立分屏，任务列表 `Space qt`、调试界面 `Space du` 和 `:WorkbenchHealth` 各自保留。

重开后，未恢复的历史对话和草稿都从 `Space fb` 找回，包括从未发送过的草稿。打开 Router 后才按需分页读取历史摘要，选中后才加载正文。仅查看当前项目的服务端历史可用 `Space ar`。

遇到`In use`时，CLI 或另一客户端仍持有该线程的写入权。可以继续编辑本地草稿。按 `:w` 或 Ctrl-S 会保存草稿并说明未发送的原因。等原客户端释放线程后，在原对话执行 `:CodexChat` 重试。历史恢复后核对草稿，再手动发送。当前独立连接不会接管其他客户端的任务。

**[状态栏](../../nvim-tests/codex/docs/identity.html)**　左侧是模式、文档类型、标题和未保存标记 `+`，文件保留分支和诊断。最右侧用一块底色显示行列号、搜索命中或选区大小。存在待办时显示可点击的全局计数 `1 pending`，窄屏简写为 `!1`。多个请求按请求数累计。

只有焦点所在的 Codex 对话显示模型、推理强度、上下文已用量 / 上限和周剩余，例如 `gpt-5.4  high  72k / 256k  Week 75% left`。缺少周用量时显示 `Week —`。文件和终端只保留全局待办与原有的编辑信息。运行状态、命令和耗时在对话里查看。

上下文取服务端最近一次请求的 Token 用量和有效窗口上限。缺少任一项时隐藏，切换到新模型后等待该模型回报用量。新草稿异步读取配置模型和账户额度，不会创建远端线程。源码引用和评论仍跟随来源线程，无来源时使用该项目最近使用的线程。

在对话中输入 `/statusline` 并写入，可开关默认字段，额外开启线程累计 Token、短 ID 和其他运行任务数。周额度采用服务端的七天窗口，同一项目连接下使用同一服务商的线程共享。窗口变窄时优先保留模式、文档标记、待办和编辑反馈。选项只影响本次 Neovim 会话，`Restore defaults` 恢复默认。

正常退出会保存打开过的对话和隐藏草稿。独立输入 `:qa` 或在最后一个窗口输入 `:q` 时，若有本端启动的任务，先选择留下或请求停止。停止后仍留在编辑器，等任务结束再退出。`:qa!` 允许丢弃未保存内容。程序直接调用退出命令、外部 CLI 任务和跨客户端接管不在这项保护范围内。

独立集成版默认快速退出。完成本地保存后向各项目的 App Server 请求停止，允许空闲服务在后台完成剩余请求。立即重开时旧服务可能还在退出。需要等服务完全结束时，可用 `NVIM_CODEX_FAST_EXIT=0 ~/workspace/nvim-codex-integration/run-nvim +CodexNew`。另有[独立退出诊断入口](../../nvim-tests/codex/docs/HARDENING.md#独立退出诊断)。

Workspace 保存 thread ID 或本地草稿键及视图位置，回到窗口后读取 App Server 历史和本地快照。旧的横线分隔快照在读取时迁移，保留正文、草稿和角色位置。

草稿和历史共用 Workbench 文档高亮。`nvim-cmp` 在草稿段提供 `/` 命令、`/model ` 模型和 `@` 项目文件候选。空闲时直接发送草稿和附件，沿用当前线程上下文。本地修改的历史不会随草稿发送，只有执行 `:CodexApplyContext` 并确认后才应用。操作审批独立处理。

运行中再次发送，每次由 `vim.ui.select` 选择 `Steer now`（立即介入）、`Queue for next turn`（排入下一轮）或 `Save only`（仅保存）。Esc 保留原状态。每个线程只保留一个排队项，再次选择会替换原决定。只有原轮明确成功才会自动发出，失败、中断和断线撤销排队，草稿保留。排队期间修改的后续文字不会被旧消息回执清空。

提交只有在响应或匹配的消息事件确认后才清理对应草稿。超时后对照线程历史。高频输出只更新对应回答段，保留历史编辑以及后续草稿。生成失败可用 `:CodexRetryDraft` 重填。

历史修改先保存回退前的本地快照，再按最早受影响的原生轮次重建后半段。重接入的内容以对话文本为单位。之前已注入的内容若没有更早的原生轮次作边界，仍可保存本地修改。回退已完成而接入明确失败时，可以再次执行 `:CodexApplyContext` 续接。接入结果待确认时会保留快照和状态。

左右侧栏可各自选择 Split 或 Float，默认左 Split、右 Float。用 `<` 和 `>` 改变窄栏状态，`q` 或 `Esc` 隐藏已聚焦的侧栏。Hunks 树和 Router 共用本轮补丁。可确认前后文件版本时使用 Diffview，否则显示只读补丁。两种审阅窗口都可以用 `〈Space〉as` 把选中的内容送回原线程输入框。

设置 `NVIM_CODEX_MODEL` 可单独覆盖 Neovim 启动的 App Server 模型。默认使用本机 Codex 配置。`NVIM_CODEX_HTTPS_PROXY` 可给 App Server 子进程单独配置 HTTPS 代理，未设置时继承 Neovim 的网络环境。生成失败若返回 `workspace routing discovery failed`，可以用同一目录和模型检查 App Server 的网络环境，再恢复原线程。

[开发与验收](../../nvim-tests/codex/docs/README.md) · [当前任务](../../nvim-tests/codex/docs/CURRENT.md) · [实现设计](docs/IMPLEMENTATION.md) · [首版基线](docs/DESIGN.md)

隔离验证可从当前目录执行 nvim --headless -u NONE -i NONE -l tests/smoke.lua。
