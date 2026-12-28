# ISSUE-78: Lua codemode 两处工具调用报错信息对齐（parity 小修）

状态: closed（12e05bc838 落地，合并见 main）
优先级: P3（低成本体验小修；all-in Lua 后模型 100% 走 Lua，报错可读性直接影响模型自纠错率）
来源: 2026-12-26 删除 QuickJS、迁移 codemode E2E 到 Lua 时由迁移 worker `fx-lua-e2e` 发现并核对（`.agents/tasks/T-72-qjs-e2e/migration-notes.md` 第 5、6 条）

## 背景

QuickJS 移除后 Lua 是唯一 codemode 引擎，但迁移 E2E 时发现 Lua 路径在两类错误上给出的反馈比原 JS 桥简略，模型写错脚本时少了一次靠提示自我纠正的机会。

## 两个已核锚点的具体缺口

1. **`tools.call` 未知工具名没有复用现成的 did-you-mean 提示**（改动约 3 行）：
   - 位置：`src/tools/codemode/lua_host.zig:749-753`（`toolsCall` 里 `bindings.findIn(host.tool_face, name) orelse` 分支手写了 `unknown tool: {s}`）。
   - 同文件 `:995` 已有现成的 `raiseUnknownTool(host, l, name)`（被 `describeTool` 的 `:989` 使用），它会拼 `did you mean: ...` 和 `use searchTools("...")` 提示。
   - 修法：把 `:750-753` 的手写报错改为调用 `raiseUnknownTool(host, l, name)`。
   - 注意：统一后 `unknown tool: run_script` 的文案会变成 `unknown codemode tool: run_script...`，同步更新 `tests/e2e/codemode-admission.test.ts` gate-closed 用例和 `tests/e2e/codemode-admission.test.ts` 的 unknown-tool 用例（恢复原来断言 did-you-mean 建议的版本，比当前弱断言更强）。
2. **参数不合法（`InvalidToolArguments`）时未拼上字段级错误详情**（改动约 10–20 行，需先定位 getter）：
   - 位置：`src/tools/codemode/bridge.zig:114-118` 执行工具前把 `&state.nested_argument_error` 传给工具参数校验；`:48-49` 附近有读取 `state.nested_argument_error.text` 的函数（JS 桥原先用它把字段详情附到工具错误里）。
   - 缺口：`lua_host.zig` 的 `toolsCall` 在 backend 失败时只抛 `codemode tool {name} failed: InvalidToolArguments`（或对应 `@errorName`），没带上 `nested_argument_error`（例如告诉模型字段应叫 `command` 而非 `cmd`）。
   - 修法：在 `lua_host.zig` 抛出参数校验失败前读取 `bridge` 的 argument-error 详情并拼到错误消息后（注意生命周期在单次调用内有效即可，或 dupe 到 arena）。
   - 验收：把 `tests/e2e/codemode-admission.test.ts` 的 `"run_command with the wrong key names the field it wanted"` 用例断言改回包含字段详情（如期望 `command` 字段提示）作为红测先行，修复后转绿。

## 范围约束

- 不动 Lua 的 `tools.call` 同步语义、不动 `raiseUnknownTool` 现有格式（供 `describeTool` 使用，已有测试依赖其前缀）。
- 两条各自独立，可一起做也可拆开做；TDD 红测先行 + 真机或 fake gateway 验收。

## 落地记录（2026-12-28）

- 修 1：tools.call 未知名复用 raiseUnknownTool（did-you-mean + searchTools 提示），gate-closed 用例前缀同步。
- 修 2：InvalidToolArguments 追加 backend.argument_error 字段详情（conv arena 拼消息，其他错误文案不变）。
- 4 条新增窄单测（含 stale detail 不污染其他错误）；红绿证据与真机 acceptance.log 在 .agents/tasks/T-78-pack/。
- 打包清理 codemode-admission 7 条权限波 stale：1 整删（caution）、6 改写保覆盖面（parity 保执行一致、derived face 改断言写入落地、head-summary 用返回式失败、TUI 两条改无审批顺序执行）。
- 验收：全文件 32/0（worker 与 conductor 各亲跑，conductor 110.16s EXIT=0）；lua host 窄单测合并后 75/75；真机两处新文案实测输出核对。
- 附带观察（未修，独立小 issue 候选）：admission 阶段抛出的嵌套错误不入 nested 账本，pcall 后模型看不到该次失败记录（tool_admission/bridge 层面）。
