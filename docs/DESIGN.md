# Neovim 中的 Codex 集成

## 设计增量 · 从 Codex 扩展到多种 Agent

**v2.1 交付约束**　现有和新增插件各自独立 Git 仓库、测试与版本。配置只保留装配、偏好与键位。各仓的公开接口、现有实现迁出位置与验收条件见[拆分清单](../../../nvim/docs/agent/OWNERSHIP.md)。

[统一设计 v2](../../../nvim/docs/agent/README.md) 将会话归属、工作记录、待办、来源窗口、轮次搜索和恢复抽成通用行为。项目身份与本机位置分开，新建时主动选择 Agent，已有会话固定归属。Workspace 与双侧栏保留交互职责，Codex 和 OpenCode 分别证明自己可以执行的动作。

以下是历史首版，保留用于回溯。浮动聊天、独立输入框和早期侧栏清单已被[现有交互](../README.md)取代。后续以普通 Markdown 对话、末尾草稿、原生写入和现有双侧栏为基准。

## 首版记录

这份文档记录已接入的首版。已确认的双侧栏、普通对话与草稿浮窗的后续实施见 [实现设计](IMPLEMENTATION.md)。

## 界面和焦点

Canvas 是普通 Neovim 窗口。源码、终端和 Diffview 都使用各自原生交互，Codex 提供可寻址的线程、源码位置和补丁。左侧 Documents、右侧 Tools 和居中的 Codex Chat 按需呼出。

| 界面 | 内容 | 打开条目后的焦点 |
| --- | --- | --- |
| Documents | 打开的文件、普通终端、已有 Floaterm 终端、当前项目已使用的 Codex 线程 | 回到发起操作的 Canvas，或进入终端宿主、聊天草稿 |
| Tools | 保留 Explorer、Git Status、Tests、Tasks、Debug 等原有工具；Git Status 规划 Working Tree 和 Hunks 两个视图 | 保留各工具的原有焦点与按键，选 hunk 进入审阅 |
| Codex Chat | 顶部流式消息，下方多行草稿，组成同一个居中浮层 | `Tab` 在草稿和消息间移动，关闭时回到 Canvas |
| Router | Documents、项目线程历史、本轮 Hunks | 关闭 picker 后执行相应条目的打开动作 |

左右抽屉按标签页维护位置和选中项，共享相同的宽度断点和视觉层级。首版同一时刻展示一个侧边抽屉，避免窄窗口内互相遮挡。呼出聊天时收起侧边抽屉。左边使用 Workbench 的 drawer geometry，镜像列位置。右边继续由现有 Workbench 管理，打开前保留工具及已有快照。快捷键 `Alt-j/l` 仍用于 Canvas 文档的快速切换。后续将 Canvas Document Band 收敛为当前文件和修改状态，文件列表交给 Documents。

Documents 和 Router 通过 `documents.items` 读取同一份条目，调用同一个打开动作。文件、终端来自 Workbench 的正常文档枚举，Floaterm 适配器只收录已有终端。线程条目使用 thread ID，消息、草稿、补丁和抽屉的 scratch buffer 都排除在文档列表及 Workspace 快照之外。长文件名与路径在抽屉内折行，Router 同时匹配名称与路径。

### 视觉规则

由现有 Workbench 主题定义颜色。抽屉的正文使用 `WorkbenchPanel`，标题使用现有 Tool Strip，选中行使用 `WorkbenchFocus`，路径使用 `WorkbenchTextMuted`，修改标记使用 `WorkbenchStateAttention`。聊天的边界、标题、补全候选和错误提示同样复用现有高亮。消息文件引用沿用 Markdown 语法，补丁沿用现有 diff 语法。主题切换由同名高亮组传播到已打开的窗口。

## 项目与会话

记录由三个身份组成，Workspace session 名、规范化项目或 worktree 根、Codex thread ID。发起操作时优先使用包含 Canvas 文件的最深 Workspace 项目根，其次采用该 tab 的活跃项目、当前 Git 根或工作目录。每个项目按需启动一个 App Server 子进程并共享其线程状态。线程内相对路径由其原始 `cwd` 解释。

用户打开聊天时优先恢复当前 Workspace 和项目记住的线程。没有引用时打开新线程草稿。用户也可以从 Router 选择一条历史记录，确认后才 attach。首版历史按项目根精确查询，分页显示标题并索引 thread ID。后续通过线程原始目录与项目根的已知关系实现子目录历史和历史预览。显式新建在第一次发送或设置目标时创建线程。

```text
Workspace session ─ project root ─ thread ID
                                    ├─ transcript buffer、draft buffer
                                    ├─ 运行状态和 Codex goal
                                    └─ 最新轮次的统一 diff
```

在 `stdpath("state")` 保存同名 Workspace 的关联记录，使用临时文件加原子替换。Workspace 的保存、加载、改名和删除事件与该记录同步。加载时只恢复引用，重新打开聊天才请求线程。未命名 Workspace 的引用及未提交草稿留在当前 Neovim 进程。历史消息由 App Server 提供，快照可用性随服务与线程恢复。两个 worktree 的真实路径不同，关联独立。

异步结果携带项目、线程和轮次身份。切换 tab、Workspace 或项目后，迟到的回调可以更新原线程状态，切换窗口须重新校验发起范围。关闭聊天仅关闭界面，发送中的轮次仍归原线程。首次使用、断线和错误均由聊天状态、通知及现有 Router 入口反馈。连接断开后，再打开线程或发送时重新 attach，不重发未确认的消息。

## 聊天与源码

消息和草稿底层使用两个原生 buffer，共用一个浮层。消息只读，沿用普通模式搜索、Visual 选择、复制和 `gf`。草稿有独立撤销历史，保留多行编辑，`Ctrl-S` 发送。发送回执到达时仅清除仍与提交时相同的草稿。输出按消息 ID 合并增量，光标停在末尾时跟随，正在查阅旧内容时优先保留阅读位置。

草稿在首行使用 Tab 补全 slash 命令。`/resume` 是 Router 历史入口。`/goal` 对应 App Server 的 get、set、clear，暂停和继续只更新状态。后续由同一命令表补充帮助、状态面板以及 `@` 文件和上下文补全。

从消息到源码，解析 Markdown 文件引用、`file://` 地址和 `path:line:column`，通过 Canvas 打开，Neovim 会复用已加载的 buffer。首版能跳到起始行列。从源码到聊天，用 `<Space>as` 捕获位置与 Visual 文本，buffer 有未保存改动时携带光标所在行的实际内容。后续统一源码与 diff 两侧的范围对象，保留选区列、关联轮次、原始文本、上下文预览与逐项移除。定位失败时保留历史补丁作为可阅读的证据。

## Working Tree、Hunks 和 Diffview

Git Status 的 Working Tree 展示当前 Git 暂存和未暂存状态。Hunks 展示当前工作区和线程在当前轮或最近轮次收到的 Codex 补丁，按文件分组。侧栏树可逐项展开，Router 按文件路径、标题和补丁文本模糊搜索同一份数据，包含折叠文件下的 hunk。两个入口记录同一个范围，同一条记录使用相同的审阅动作。

```text
turn/diff/updated → 线程和轮次的 cumulative diff → 文件／hunk 快照
                                                        ├─ Git Status → Hunks 树
                                                        └─ Router → Hunks 搜索
                                                                ↓
                                                       共用定位和审阅动作
```

首版 `changes.items` 对最新轮次补丁建立检索条目，Router 打开原始 hunk 的只读补丁浮窗。按 `gf` 可回到可用的新侧源码起始位置。新轮开始时清除上轮的列表，待新补丁到达后再展示。

下一阶段在 Workbench Git Status 宿主增加 Working Tree／Hunks 切换，由插件提供快照、文件分组和打开动作。Diffview 通过自定义文件数据读取已证实属于该轮的前后内容，定位所选 hunk。快照按项目、thread ID 和 turn ID 归属，记录旧路径、新路径、两侧行范围、新增、删除和重命名等状态。Diffview 的两侧缓冲区各用独立 revision identity，避免缓存别名。对于只有补丁的结果，继续展示原始补丁。使用工作树或 Git HEAD 作为任意一侧前需要验证对应版本，否则容易把用户本地修改混入 Codex 审阅。

后续在 Diffview 的任一侧发起评论，捕获补丁侧、路径范围和相应的精确文本。评论加入线程草稿，提交前可调整。返回后恢复左右抽屉、Router 查询或原审阅位置。手工改动与 Codex 改动同时存在时，从侧栏树和 Router 打开同一 hunk 应落在同一个版本及位置。

## 后端与实现边界

首版使用 `codex app-server --listen stdio://`，通过 JSONL 发送请求，按请求 ID 接收响应，按线程和轮次处理通知。选用 App Server 是为了直接获取 thread、goal、turn diff 和运行状态。保留用户的模型、账户、命令审批和沙箱配置。命令与文件改动审批通过现有 `vim.ui.select`，显式选择后才回复请求。关闭选择器回复取消，暂不支持的服务端请求显式返回错误。通用表单授权与用户输入请求作为独立适配扩展。

| 阶段 | 范围 | 验收 |
| --- | --- | --- |
| 首版 | 独立插件、左右抽屉交接、共享文档来源、项目线程恢复、原生聊天与草稿、源码往返、目标命令、Router 补丁 | 普通文件、终端、线程可从 Documents 和 Router 打开；重新打开聊天保留草稿；Workspace 切换在线程间正确归属 |
| 审阅 | Git Status Hunks 树、共享快照筛选、Diffview、位置化评论 | 同一个 hunk 从树和模糊搜索打开可定位到同一位置；覆盖新增、删除、重命名及本地交叉改动 |
| 细化 | 历史预览及子目录、compact Document Band、上下文补全和细粒度编辑、更广服务端请求与后台连接 | 不同 worktree、长列表、窄窗口、主题切换、断线、历史页和多个异步审批具有确定行为 |

[Codex App Server 协议](https://learn.chatgpt.com/docs/app-server) · [Neovim 界面与浮窗接口](https://neovim.io/doc/user/api.html#api-floatwin)
