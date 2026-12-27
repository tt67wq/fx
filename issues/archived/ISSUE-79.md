# ISSUE-79: codemode 展示对齐 pi 风格（脚本高亮 + 嵌套调用行 + 完成摘要）

状态: closed（live 批落地 1530d67266；resume 批暂缓，重开条件：用户要 resume 详情可见嵌套段）
优先级: P2（codemode-only 已是唯一 TUI 形态，codemode 块是用户最高频看到的输出；纯展示层改进，无行为风险）
来源: 2026-12-27 用户提供 pi 的 codemode 展示截图，要求 fx 模仿该风格

## 用户原话（verbatim）

> 我想改下fx codemode的展示，可以模仿pi的风格
> 可以立个issue

## 目标形态（pi 截图拆解）

一个 codemode 块从上到下四段，同一浅色底：

1. **标题 + 脚本全文高亮**：粗体 `codemode` 标题行，下面是完整 Lua/JS 脚本，关键字（const/await/return）、字符串、数字、属性名分色（pi 是 JS 高亮；fx 已有现成高亮引擎且支持 lua profile）。
2. **嵌套调用逐行清单**：每次 `tools.call`/`tools.read` 一行：`✓ read {"path":"..."} 9ms` / `✗ bash {"command":"ls -la ..." 77ms`——状态符号 + 工具名 + 参数 JSON 单行截断 + 耗时。成功绿 ✓、失败红 ✗。
3. **完成摘要**：`Script completed` / `Wall time 0.1 seconds` / `Output:` + 输出预览；输出被截断时给 `Cut, 37665 B. Call ctx_search(...)` 式的检索指引（fx 对应 read_tool_result 提示，已有）。
4. **总耗时行**：`Took 0.1s`。

## fx 现状锚点（已核）

- **脚本展示**：transcript 现在只显示一行活动摘要，`formatCodemodeActivity`（`src/core/tooling/tool_presentation.zig:416`）提取第一条 run_command 命令或第一行有意义脚本；完整脚本在 arguments_json 里，展开视图可见但无 codemode 专用排版。
- **高亮引擎现成**：`src/ui/render_engine/transcript_blocks.zig:17` 已接 `code_highlight` + `code_highlight_languages`（markdown 代码块用），lua profile 已注册（`code_highlight_languages.zig:296,611`）。给 codemode 脚本复用即可，不用新写高亮。
- **嵌套调用记录现成但只给模型**：`NestedCallRecord`（name/outcome/duration_ms）在 `src/tools/codemode/codemode_tool.zig:208` `appendNestedCallSummary` 拼进工具结果文本（`- read_file: ok (123ms)`），**没有参数摘要**，且 UI 不按行渲染。pi 风格的 `✓ read {args} 9ms` 需要：①record 增加有界参数摘要字段（bridge.zig `recordNestedCall` 处顺手截取 arguments_json 前 N 字节）；②UI 侧把记录渲染成带符号的行。注意 ISSUE-65 的 streak identity 字段同在此结构上，别破坏。
- **墙钟时间**：工具调用本身有计时（transcript 行尾时长），但 codemode 块内没有 `Wall time`/`Script completed` 摘要段；失败体已有 `Last nested output before failure (...ms)`（codemode_tool.zig:137）。
- **输出截断指引**：capture cap 的 omitted-bytes marker 已有（`text_utils.formatOmittedBytesMarker`），read_tool_result 提示已有，对齐 pi 的 `Cut, N B` 措辞即可（可选）。

## 实施轮进展（2026-12-27）

- 前置修复已合入 main（1f4a6c7ca2）：host restore profile 链两 bug（seed.profile_explicit + movedOn 单会话存档 record 不算移组），stale 测试三波清理全部合并。
- T-79-ui 实现轮进行中（fx-fx1）：扩面裁决 live 批批准（types.zig NestedCallSnapshot + ToolResultMemory.nested_calls + tool_runtime.zig 快照填充），resume 批暂缓（resume 详情不显示嵌套段/Wall time，记为已知限制）。
- 模型侧文本语义不动；ISSUE-65 streak 窄测为回归门。

## 深勘补充（2026-12-27 conductor 亲核，实施轮直接引用）

- **参数字段已存在，无需扩面**：`NestedCallRecord.arguments_json` 已落地（ISSUE-65 时为 streak 加的，`src/core/tooling/tool_runtime.zig:826`，canonical、record_allocator 持有）。pi 风格 `{args}` 摘要直接截它前 N 字节即可，比原估少一步结构改动。
- **codemode 详情渲染的准确挂点**：Ctrl+O 全转录的 `appendDetailContent`（`src/ui/full_transcript_screen.zig:6723`）→ `appendFullSemanticArguments`（`:6621`）现在把 arguments_json 逐键打成 `script: <原文>` 纯文本行。codemode 特判在这里加：script 值走 `code_highlight.highlight(..., lua profile, ...)`（tool_group_projection.zig:770 已有同款调用范例）。
- **嵌套调用行数据来源**：`detail.result` 文本头部已含 `- name: outcome (Nms)` 摘要行（appendNestedCallSummary），但没有参数。两条路线实施轮定：A) UI 解析 result 头部行（零结构改动，但拿不到参数）；B) ToolDetailRecord 加 nested_calls 快照字段（session 持久化面要跟上，resume 才可见）。倾向 B，参数摘要来自 arguments_json 截断。
- **折叠态一行摘要**（formatCodemodeActivity）保持不动，本 issue 只改展开/Ctrl+O 详情段。
- 墙钟：detail.created_at_ms 已有；结束时间可从 outcome 事件取，实施轮核对。

## 拟定拆分（实施轮再细化）

1. **脚本段**：codemode 块展开时渲染完整脚本 + lua 高亮（复用 code_highlight，走 TranscriptBlockKind 代码块路径），折叠态保持现有一行摘要不回归。
2. **嵌套调用段**：NestedCallRecord 增参数摘要（有界，建议 ≤120B 单行截断），UI 渲染 `✓/✗ name {args} Nms` 行；模型侧文本格式保持不变（别动 appendNestedCallSummary 的既有测试 golden）。
3. **摘要段**：成功/失败态给 `Script completed`/`Script failed` + 墙钟；输出预览沿用现有 body。
4. 主题适配：fx-paper-light/dark 两套都要看（用户当前 fx-paper-light）；✓/✗ 用 Unicode 符号不用 emoji（AGENTS 规定）。

## 约束与验收

- 纯展示层：不改工具结果给模型的文本语义（模型侧 golden 全保持）；不改 codemode 执行/权限/截断行为。
- 折叠/展开、Ctrl+O 全转录、resume 重放三条路径都要一致（transcript_window TLA 模型若涉及窗口几何需同步跑 check.sh）。
- resize 矩阵单测（`src/ui/resize_tests.zig`）加 codemode 块用例；真机 tmux 验收亮暗两主题。
- UI 变更触发 macOS detector；新 E2E 文件需 corpus.json + ci-shard-weights 注册。
- 参考截图存于本 session blob（a2V7zFkLlXTX），pi 源码在 ~/.pi 可对照其渲染实现。

## 备注

- 改动量未校准（估 200–400 行级，含 record 字段扩面 + UI 渲染 + 测试）；实施前建议先开讨论轮定折叠态默认形态（脚本全文默认展开还是折叠）。

## 落地记录（2026-12-27）

- live 批合入 main `1530d67266`（impl `0af68e6a68`，+1054 行纯新增）：Ctrl+O codemode 详情四段（lua 高亮脚本 / ✓✗嵌套行含参数摘要与耗时 / Script completed+Wall time / Output 预览），折叠态与模型文本未动。
- 数据管道三跳：tool_runtime 快照 → applyToolResultMemory 透传 → worker_runtime 跨线程克隆，三次扩面均裁决批准。
- 验收：E2E codemode-display 4/0（conductor worktree+main 各亲跑一遍 EXIT=0）；窄单测全绿含 ISSUE-65 streak 回归门；corpus/shards 注册过；两主题真机截屏证据在 .agents/tasks/T-79-ui/。
- 已知限制：resume 详情不显示嵌套段/Wall time（不编造）；要 resume 可见需 PersistedToolResult+codec 扩面，单独开轮。
- 既有失败备案：codemode-admission 7 fail 为权限波遗留（基线复现，非本改动）；command help 单测 1 条基线即 fail。
