# ISSUE-81: admission 阶段抛错的嵌套调用不入 nested 账本

状态: closed（341999a903 落地）
优先级: P3（小修；模型 pcall 捕获后看不到该次失败记录，summary/UI 嵌套行/streak guard 三处都漏）
来源: 2026-12-28 T-78-pack worker 归因 head-summary 测试时发现（.agents/tasks/T-78-pack/test-report.md 第 4 条附带观察），用户拍板「附带观察也立案走小修」

## 问题

`bridge.zig:154` `const outcome = try tool_admission.requestPermissionOutcome(...)`：admission 内部抛错（如 read_file 目标解析 FileNotFound，tool_admission.zig:734 permissionTargetsForCall 以 try 直抛）时，错误经 `try` 直接冒泡出 bridge.call，**早于所有 recordNestedCall 站点**。后果：

- nested 账本无该次记录 → 模型侧 summary 无 failure 行、UI 嵌套行缺失（ISSUE-79 快照同源）、ISSUE-65 streak guard 看不到该失败。
- 脚本 pcall 捕获后继续跑，该次失败对模型完全不可见。

对照：dispatch 阶段的抛错已有 catch + recordNestedCall（bridge.zig:176-178），admission 阶段漏了对称处理。canonicalization 阶段抛错不入账是**既有意设计**（有测试钉住 "a nested call that fails canonicalization records nothing"），不动。

## 修法（最小）

`bridge.zig:154` 的 `try requestPermissionOutcome` 改为 catch：`state.recordNestedCall(tool.name, mapNestedOutcome(null, err), nestedDurationMs(...), canonical.arguments_json, null, canonical.streak_arguments_json)` 后 `return err`——与 :176 dispatch catch 完全同模式。canonical 此时已存在，参数摘要/streak 身份都有。

## 验收

- 红测先行：bridge 单测构造 admission 抛错场景（read_file 不存在路径过 admission 目标解析），断言 nestedCallCount==1 且 outcome==.failure；修前红。
- 既有 "canonicalization records nothing" 测试必须仍绿（边界不扩）。
- E2E：pcall 包 read_file(missing) 的脚本 summary 出现 failure 行（可在 codemode-admission 或 codemode-output 加断言）。
- streak 相关窄测仍绿。

## 落地记录（2026-12-28）

- 修法如拟：bridge.zig admission catch + recordNestedCall（与 dispatch catch 同模式），canonicalization 不入账边界未动。
- 红测 "a nested call rejected during admission records the failure (ISSUE-81)"：修前 expected 1 found 0，修后绿；canonicalization records nothing / nested outcome mapping / shell failures 全绿（45/45）。
- E2E 新增 "a pcall-caught missing read still records the nested failure (ISSUE-81)"：pcall 捕获后 summary 仍含 read_file: failure 行；全文件 33/0 EXIT=0（109.82s）。
- 附带发现并修复：bridge.zig 的测试从未被 main.zig test 块 import（40 条既有测试一直没进 zig build test），补一行 import 后全部编入并通过。这解释了为何 worker 报告引用的 bridge 单测名此前窄跑可见但归属存疑——它们此前只在 E2E 间接覆盖。
- fmt / check-public-surface 过；全量与 CI 留远端。
