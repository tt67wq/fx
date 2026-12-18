# ISSUE-66: 完成判定交给 jev Noul（看测试输出不看自述）

状态: closed（2026-12-18 用户裁决 won't fix，性价比不高）
优先级: P2（把 AGENTS.md 纪律变机器门，防虚假 ready）
来源: Harness²+Jev 文章「做完了吗」决定；AGENTS.md「tests pass ≠ ready」口径
关联: ISSUE-65（同批 jev 演进）；typesafe_permission_reviewer.zig（jev 接入模板）

## 问题

AGENTS.md 要求「宣布 ready 前必须真机驱动验证，tests pass 不等于 ready」，但这靠 agent 自觉，无机器判定。模型可能跑过测试就自称完成，跳过真机交互验证。文章主张：完成判定应对最新测试输出做 Noul，不用智能体自己写的总结。

## 方案

turn 收尾时（appendFinishedPrompt 路径，app_callbacks.zig:285/1604/1612），若本回合跑过测试，对最新测试输出做一次 jev Noul「是否真通过、可否放行 ready」：
- 输入：最新测试命令的真实 stdout/stderr + 退出码（非模型自述）。
- 高置信度通过才放行；低置信度或失败则注入提醒，要求补真机验证。
- 复用 typesafe_permission_reviewer.zig 的 jev 接入（typesafeai/jev，TYPESAFE_API_KEY）。

## 验收口径

- 红测：构造「测试输出含失败但模型自述完成」，断言 Noul 拦下、注入补验证提醒。
- 测试全绿+真机验证过时不误拦。
- 无 TYPESAFE_API_KEY 时优雅降级（不阻断，沿用现有 reviewer 降级口径）。
- 收益埋点：拦截后是否真的补了验证；无收益按 MEMORY 教训归档。

## 备注

- 行数粗估 50–100，未核 turn 收尾钩子确切位置与测试输出捕获点。
- 需确认 typesafe 配额与延迟预算（每 turn 收尾多一次 jev 调用）。
- 「本回合是否跑过测试」的检测口径未定（命令名匹配 zig build test/bun test 等）。
- 与 ISSUE-65 可共享 jev 调用基建，建议同批评估。


## 裁决（2026-12-18，用户拍板 won't fix）

两个待核口径核完：
- 测试输出捕获点可行：FinishedPrompt.turn.execution.tool_steps[].tool_results[] 带 tool_name/output/command_process_presentation.exit_code，钩子 app_callbacks.zig:285/1604/1612。
- 配额/延迟有真问题：jev 超时 30s+一次重试最坏约 60s，同步等会卡 turn 收尾 UI；权限审查降级是 hold action（阻断），与 66 要不阻断只提醒语义相反；当前 review_model=deepseek-flash 且 full-access，jev 未启用。

推荐异步判定+下一回合注入提醒（零 UI 阻塞但事后提醒非实时拦截）。用户裁决：性价比不高，不做。

重开条件：出现虚假 ready 造成真实事故，或 jev 上游提供低延迟（<3s）判定端点。
