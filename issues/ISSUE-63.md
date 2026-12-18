# ISSUE-63: compact_at 阈值进状态行，nudge 增加模型侧通道

状态: open（待拍板，小修）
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
