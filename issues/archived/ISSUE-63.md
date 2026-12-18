# ISSUE-63: compact_at 阈值进状态行，nudge 增加模型侧通道

状态: closed（2026-12-18 落地）
优先级: P3（几字节改动，收益待验证）
来源: 2026-12-18 近 7 天 session 演进点挖掘（排名第 3）；FreeHand 文章答复曾提及

## 问题

当前 nudge（上下文占用提醒）只给人看，模型自己不知道上下文快满了，无法主动收敛读取或提前 compact。

## 方案

把 compact_at 阈值写进状态行（orchestrator.zig:5955 附近，几字节），让模型侧也能感知上下文水位。可选：nudge 同时经 pending_context_notes 通道送达模型。

## 验收

- 状态行含 compact_at 信息。
- 真机验证模型能读到该信息（trace 或输出观察）。
- 窄跑相关测试绿。

## 备注

- 与 ISSUE-57 的模型侧通道设计（pending_context_notes）有重叠，可复用其验证结论。
- 收益需埋点验证：模型是否真因此缩短输出/减少大读取；无收益则按 MEMORY 教训归档。


## 修复记录（2026-12-18）

前提大半已由 T-47 落地（模型侧每回合上下文状态行）。本次增量：状态行追加 compact_at 阈值，让模型知道何时触发自动压缩，不只知道多满。

- orchestrator.zig 状态行改为 `[fx] context X / Y tokens (Z%), compact at N`（N=formatContextTokenCount(point)）。
- 红测先行：gateway_flow.zig 状态行测试加断言 `compact at 12,800`，改前 FAIL 改后 PASS。
- 验证：直接跑测试二进制 27/27 全绿（绕过 build 缓存，MEMORY 教训）；真机 tmux 同进程两回合，第二回合请求体含 compact at，PASS。
- 注：calibration 是 agent 内存字段，resume 不恢复（T-47 既有行为），状态行只在长会话内出现，非本次引入。
