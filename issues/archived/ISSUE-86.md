# ISSUE-86 — orchestrator 主干切阶段 + 交叉场景 TLA+ 建模（PLAN.md P2+P3）

- **状态**: closed（2026-12-31 三签合入）
- **立案**: 2026-12-31
- **来源**: PLAN.md P2+P3（P1 已完成，ISSUE-85 归档）
- **对象**: src/core/agent/runtime/orchestrator.zig processQueuedPromptLoop（:7627，5,356 行 / 481 分支）

## P2 交叉场景 TLA+（fx-fx1）

缺口（2026-12-31 核实）：现有模型覆盖 recovery / empty-reply / prompt_context / session TurnStream（压缩对视图的影响），但「压缩×工具批×取消」「steering×收尾」的 step 边界交叉时序无模型。
做法：照 tests/tla/agent_runtime/EmptyReply.tla 形态建 StepBoundary.tla + check.sh + 变异 cfg（每个变异钉一条性质）。

## P3 切阶段（fx-fx2，机械搬移）

processQueuedPromptLoop 切五阶段函数（prepareStep / sendRequest / consumeStream / executeBatch / finalizeStep，命名可按实际代码调整），共享局部变量收进 StepState。纯搬移不改行为。
安全网：gateway_flow.zig 9,910 行 + orchestrator 内嵌测试 + agent_runtime TLA 驱动 + P2 新模型。
分支构成已核实：业务 81% / cancel 7% / error 守卫 7% / 可选回调 3%——不打折，全量搬。

## 验收

- P2：check.sh 全 cfg 预期判定（设计 pass、每个变异被对应性质抓住）
- P3：zig build test 全量编译+相关宽扫绿；gateway_flow 全绿；行为零变化（测试零改断言）；阶段函数各 ≤1200 行
- 合并后 conductor 真机驱动一轮

## 串行域

两 worker ownership 不相交（tests/tla/ vs src/core/agent/runtime/），但 P3 合并前 P2 模型须先绿（模型是搬移的验收权威）。git 合并串行由 conductor 做。

## 落地记录（2026-12-31）

- P2 模型：1d9ba15d8b 合入 519a6735fc。StepBoundary.tla + 8 cfg，check.sh 8/8 预期判定（conductor 与评审员各自亲跑）。
- P3 切阶段：0b61a56c6c 合入 46ea67a32e。5,356 行 → 14 个阶段函数（最大 1,141）+ 主循环 437 行 + 5 个状态结构体；断言/test 块/tests 目录零改动（grep 实测 0）。
- 独立评审：fx-fx1（模型作者）pass，38 条 defer 逐条对照 + 12 条时序抽查，两处位置偏移核实不可观测（arena 语义论证）；六条模型性质在切后代码逐条对上；基线唯一预存 fail（subagent authority expected 2 found 1）双跑归因。
- conductor 合并后亲验：gateway_flow 271/271、orchestrator 宽扫 0 fail、TLA 8/8、fmt 0、真机 tmux 一轮对话正常（含 thinking 渲染）。
- 备案：subagent authority 预存单测失败仍在（基线问题，另行处理）；P4（决策抽纯函数）待拍板。
