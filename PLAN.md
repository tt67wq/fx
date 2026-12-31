# PLAN

所有待施工功能的唯一台账。新计划一律追加到本文件；完工即移出正文（历史看 git log 与 issues/archived/）。
每项标状态：待拍板 / 已拍板待施工 / 施工中 / 挂起（附重开条件）。

## 总览

| 项 | 状态 | 优先级 |
|---|---|---|
| orchestrator 复杂度削减（P1-P4） | P1/P2/P3 完成（ISSUE-85/86 归档）；P4 待拍板 | 长期按需，逐块抽决策纯函数 |
| ISSUE-69 provider 原生压缩移植 | 挂起（用户拍板不管） | 重开条件见 issues/ISSUE-69.md |
| 去掉 subagent 模块 | 方案A施工中（ISSUE-87，批1工具面已派发；批2核心删除串行在后） | 见下节；conductor worker 用独立 fx 进程不依赖此模块，移除不影响派轮 |
| subagent authority 预存单测失败 | 挂起（2026-12-31 拍板不急修） | 「a profile that sets tools decides them from fx's own, and one that sets none copies its parent」expected 2 found 1；基线 19707f08aa 即红，T-86 双跑归因非搬移引入；修时先核 profile 工具选择语义；若 subagent 移除先落地则此项随之消亡 |


## 去掉 subagent 模块（方案A已拍板，施工中 ISSUE-87）

用户指令: 「PLAN新增：去掉subagent模块」。参照 MCP/fast 移除波先例。

### 影响面实测（2026-12-31）

- 核心: src/core/subagent/ 12 文件 11,158 行 + src/tools/agent/subagent.zig
- 引用面: 109 个 src 文件含 subagent（大头 core/app 17、core/agent 17、core/session 12、core/tooling 6、ui 12+）；orchestrator.zig 内 149 处
- E2E: 12 个文件涉及（多为混合文件需适配非整删）；TLA agent_runtime 驱动需核
- 会话兼容: 子会话记录在父 log + relationship-index.bin，session codec 有 subagent 事件类型——旧 session 回放兼容要留解析容忍（照 fast 波 legacy 口径）

### 方案选项（拍板用）

- A 物理移除（照 MCP 方案 2）: 删模块+工具+UI 展示+测试，orchestrator 149 处接线剥离，session 留 legacy 解析容忍。工作量最大（orchestrator 刚切完阶段，剥离面集中在 executeCallAction/finalizeStep），估一轮 conductor 多 worker
- B 隐藏工具面（照 ask/pr/issue 先例）: 模型目录不再 advertise subagent 工具，代码保留。几行级，但违背历次「一次铲干净」偏好，留死代码
- 已拍 A（2026-12-31）。worker_runtime clone 委托经核实服务主 agent 工具事件队列，非 subagent 专用——保留，P1 成果不作废（用户条件式授权未触发）

### 前置核实（开工前）

- vision.zig/ask_user_question.zig 与 subagent.zig 同目录但独立，确认不被连坐
- worker_runtime.zig（P1 刚收敛的 clone 委托）与 subagent 的耦合度——跨线程事件克隆是否只为 subagent 服务，若是可一并删（P1 成果部分作废需知悉）
- ISSUE-65 失败护栏的 nested 链是否依赖 subagent 路径（codemode nested 不依赖，须核实）

## orchestrator 复杂度削减（待拍板，2026-12-30 立案，未核实项已核完）

对象: `src/core/agent/runtime/orchestrator.zig`（13,234 行 / 284 函数 / 85 import，全仓最高）。
病灶: `processQueuedPromptLoop`（:7627，5,356 行 / 481 分支，占全文件 40%）。周边 30 个卫星文件拆的都是零件，主干七种职责（恢复/压缩/请求/收流/nudge/工具批/steering）没拆。难点在交叉场景，不在单条职责。

### P1 消灭手工拷贝点（已完成：ISSUE-85 归档，107e9a9431，三签齐）

同名字段清单现存 3 份（2026-12-30 核实）:
- `types.dupeToolResultMemory`（types.zig:1537）: 全字段 15/15，3 个生产调用点（orchestrator:3876 / parallel_execution:387 / tool_batch:207）。
- `worker_runtime.dupeToolResultMemory`（worker_runtime.zig:4609，私有窄化版）: 只拷 11/15，静默丢 review_feedback / tool_images / tool_image_handle / committed_file_presentation。ISSUE-79 只补了 nested。刻意还是遗漏未判定——动手第一件事裁定；若遗漏即活 bug。
- `applyToolResultMemory`（execution_memory.zig:1254）: 浅转发 8 字段（所有权转移语义），5 个调用点。

修法: 快照结构体自带 clone，字段只写一遍。验收: 哨兵字段红测（漏写 clone 即红）+ 现有窄测全绿。

### P2 交叉场景 TLA+ 建模（已完成：StepBoundary.tla，tests/tla/step_boundary/）

缺口: 压缩×工具批×取消、steering×收尾无模型。照 tests/tla/recovery 形态建模 + 反例断言。481 分支搬移必须有权威验收。

### P3 按阶段切主干（已完成：14 阶段函数 + 5 状态结构体，主循环 437 行）

processQueuedPromptLoop 切 prepareStep → sendRequest → consumeStream → executeBatch → finalizeStep 五阶段，共享局部变量收进 StepState。纯搬移不改行为。安全网: gateway_flow.zig 9,910 行 + P2 模型。
分支构成已核实（478 处）: 业务 81% / cancel 7% / error 守卫 7% / 可选回调 3%。「错误分支占三成可自然瘦身」已证伪，工作量按全量估。

### P4 决策抽纯函数（长期按需）

照 recovery 模式（无 I/O 无时钟无分配，step(state,event)->Plan）。候选: 该不该压缩 / 空回复催不催 / steering 接不接。

### 不做

推倒重写、换架构: 卫星边界已画对，重写作废 TLA+ 与测试锚点。

### 顺序与开工条件

P1 独立小轮 → P2+P3 同轮 conductor（TDD 红先行 + 三签 + 真机门）→ P4 按需。用户拍板后立 ISSUE 引用本文件。

## 历史（已完工，仅存目）

- T-23b codemode 超时部分输出/预算/轮询引导方案（2026-11-19，ISSUE-23 已闭归档；原 plan.md 333 行全文见 git 历史 6b3897d68c。QuickJS 时代产物，引擎已换 Lua，锚点失效，不再维护）。
