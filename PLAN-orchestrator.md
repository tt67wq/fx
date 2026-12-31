# PLAN: orchestrator 复杂度削减

状态: 待拍板（未开工；两处未核实项已核完，2026-12-30）
立案: 2026-12-30
对象: src/core/agent/runtime/orchestrator.zig（13,234 行 / 284 函数 / 85 import，全仓最高）

## 病灶实测（2026-12-30 数据）

- 真正的怪物是 `processQueuedPromptLoop`（:7627 起，5,356 行、481 处分支，占全文件 40%）。
- 周边已拆 30 个卫星文件（tool_batch、parallel_execution、resend_strategy…），拆出去的都是零件，主干流程没拆：恢复检查、压缩、发请求、收流、空回复 nudge、工具批、steering 七种职责挤在一个函数里。
- 复杂度形态是「深而宽」：每条职责单独不难，难在交叉（压缩×工具批、取消×恢复、steering×收尾）。

## 思路（按性价比排序）

### P1 消灭手工拷贝点（小、治本，先做）

- 病灶：execution_memory / worker_runtime 存在逐字段 dupe 的快照拷贝点，加字段要同步改多处。ISSUE-79 live 快照丢 nested 字段的根因即此（当时三处：orchestrator 重建、execution_memory.zig:1254 applyToolResultMemory、worker_runtime.zig:4609 dupeToolResultMemory）。
- 修法：快照结构体自带 clone 方法，字段只写一遍；拷贝点从 N 变 1。
- 已核实的拷贝点现状（2026-12-30）：
  - `types.dupeToolResultMemory`（types.zig:1537，全字段 15/15）：3 个生产调用点（orchestrator:3876、parallel_execution:387、tool_batch:207）。
  - `worker_runtime.dupeToolResultMemory`（worker_runtime.zig:4609，本地私有版）：只拷 11/15 字段，静默丢 review_feedback、tool_images、tool_image_handle、committed_file_presentation 4 个字段。ISSUE-79 修 nested 时只补了 nested，这 4 个仍丢——刻意窄化还是遗漏未判定，P1 动手时先裁定（若刻意，写明理由；若遗漏，即活 bug）。
  - `applyToolResultMemory`（execution_memory.zig:1254）：浅拷贝转发 8 字段（所有权转移语义，非 dupe），5 个调用点。
  - 结论：P1 的「clone 只写一遍」成立且更紧迫——同名字段清单现存 3 份（全量 dupe、窄化 dupe、浅转发），worker 窄化版是最高危一份。
- 验收：加一个哨兵字段的红测（新字段不写 clone 就编译错/测试红），现有窄测全绿。

### P2 交叉场景 TLA+ 建模（P3 的前置门，不是可选项）

- 现有模型：recovery / prompt_context / cache_warming / session。
- 缺口：「压缩×工具批×取消」「steering×收尾」的交叉时序没有模型。
- 做法：照 tests/tla/recovery 的形态，给 step 生命周期交叉场景建模 + 反例断言。
- 理由：481 分支的搬移必须有权威验收，否则靠人肉回归。

### P3 按阶段切主干（机械性强，一轮 conductor）

- 把 processQueuedPromptLoop 切成 prepareStep → sendRequest → consumeStream → executeBatch → finalizeStep 五个阶段函数，各 800-1000 行。
- 纯搬移不改行为；循环内共享局部变量收进 StepState 结构体（这本身是收益：跨阶段存活状态显式化）。
- 安全网：gateway_flow.zig 9,910 行测试 + P2 的模型。
- 已核实分支构成（2026-12-30，脚本分类 478 处分支行）：业务逻辑 388（81%）、cancel/stop 38（7%）、error/null 守卫 35（7%）、可选依赖回调 17（3%）。
  - 原「错误处理占三成」估计被证伪：切阶段不会靠甩错误分支自然瘦身，收益主要来自职责分离与 StepState 显式化。P3 工作量按全量分支估，不打折。

### P4 决策抽纯函数（长期，按需逐块）

- 照抄 recovery 模式：不做 I/O、不读时钟、不分配，只算 step(state, event) -> Plan。
- 候选决策：「该不该压缩」「空回复催不催」「steering 接不接」。
- 收益：每个决策可单独穷举/TLA+ 证明，主干只剩执行 plan。改动量最大，不必一次做完。

## 不做的事

- 推倒重写、换架构（事件总线等）：30 个卫星文件边界已画对，问题只在主干没切完；重写会作废 TLA+ 与测试资产锚点。

## 推荐执行顺序

P1（独立小轮）→ P2+P3（同一轮 conductor：worker 拆阶段 + 模型守门，TDD 红先行 + 三签 + 真机门）→ P4（长期按需）。

## 开工条件

用户拍板。开工时按惯例立 ISSUE 编号并引用本文件。
