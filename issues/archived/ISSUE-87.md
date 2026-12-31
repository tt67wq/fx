# ISSUE-87 — 物理移除 subagent 模块（PLAN「去掉 subagent 模块」方案 A）

- **状态**: closed（2026-12-31 三签合入）
- **立案**: 2026-12-31
- **用户拍板**: 「拍 A，按惯例立 ISSUE 红测先行派轮；worker_runtime clone 委托若确认只服务 subagent 就一并删，P1 那部分作废我认了。」

## 前置核实结论（conductor 已核，2026-12-31）

**worker_runtime clone 委托不删**：dupeWorkerEvent/dupeToolResultMemory 的生产调用链是 app_worker_runtime.zig:692/:1854 → agent.worker.pushEvent——这是主 agent 自己的工具执行事件队列（codemode 后台工具也走它），不只服务 subagent。P1 成果保留。用户授权是条件式（「若确认只服务」），条件不成立，照实保留并在此备案。

## 影响面（立案时实测）

- src/core/subagent/ 12 文件 11,158 行 + src/tools/agent/subagent.zig
- 109 个 src 文件引用；orchestrator.zig 149 处（P3 切阶段后集中在 executeCallAction/finalizeStep 工位）
- E2E 12 文件涉及（混合文件适配非整删）
- session codec 含 subagent 事件：旧 session 回放留解析容忍（照 fast 波 legacy 口径），不 hard-reject
- 同目录 vision.zig / ask_user_question.zig 独立，不连坐
- ISSUE-65 失败护栏 codemode nested 链不依赖 subagent（bridge recordNestedCall 走 codemode 自己的路径）
- conductor 派轮走独立 fx 进程，不受影响

## 红基线

tool_projection.zig「subagent stays out of the model projection even when the host offers it (ISSUE-87)」：subagent_available=true 仍不得 advertise。修前 38/39 红。

## 分批方案（ownership 不相域）

- 批1（fx-fx1）: 工具面+投影+catalog——builtins/tools.zig subagent spec、tool_projection 门与 guidance、tool_runtime 注册、codemode catalog 排除、相关单测。验收=红测转绿+窄扫。
- 批2（fx-fx2）: 核心删除——src/core/subagent/ 整目录、tools/agent/subagent.zig、orchestrator/app/session/UI 引用剥离、session legacy 容忍、E2E 适配、TLA 驱动核对。依赖批1 合入后开工（避免同文件冲突）。
- 评审（批2 完成后）: 独立评审 + conductor 真机门。

## 验收（合并门）

- 红测绿；zig build 0 err；gateway_flow/orchestrator/tool 宽扫 0 新增红
- src 内 subagent 引用仅剩 session legacy 解析容忍与历史注释
- E2E 涉及文件适配后绿；corpus/weights 无 stale 条目
- 真机：一轮对话 + codemode 工具批正常；旧 session（含子会话记录）resume 不崩
- 挂起的 subagent authority 单测失败随模块删除消亡（PLAN 已标注）

## 落地记录（2026-12-31）

- 批1 工具面：1153d20e91 合入 5e83105933（9 files +34/-261，红测 38/39 红转 19/19 绿）。
- 批2 核心删除：cdb48a222d 合入 8a5e202688（86 files +1,002/-21,265，物理删 14 文件，7 commit 每批编译绿）。
- worker_runtime clone 委托保留（前置裁定：服务主 agent 工具事件队列，条件式授权未触发，P1 成果完好，diff 0）。
- legacy 容忍：session_child_legacy.zig 等解析容忍 + agent_mail 只读卡片；评审员真 TTY 实测父 session resume 正常、子 session 直开拒绝文案正确；conductor 合并后另抽真实旧 session（4lQWktSv5-Zw，112 turns 含 subagent 记录）resume 正常渲染。
- 独立评审：fx-fx2 pass（5f3898771b）：62 剩余文件逐个归因无可达执行分支、枚举 tag 惰性核实、双全量对照（19 条基线 fail 逐条一致，唯一差异=subagent authority 预存 fail 消亡；4 条 command_runner 计时 flake 焦点复跑 120/120 绿归因环境）、agent_mail 只读核实、真机对话+codemode 工具调用。
- conductor 合并后亲验：build 0、红测绿、gateway_flow 251/251、fmt/surface 0、--version stderr 0、tmux 真机对话正常、真实旧 session resume 正常。
- 挂起的 subagent authority 预存单测失败随模块删除消亡（PLAN 对应条目已销）。
- 备案：全量 19 条基线预存 fail 仍在（permission 波遗留等，另行处理）；CI 全量兜底。
