# ISSUE-85 — ToolResultMemory 手工拷贝清单三份并存，worker 私有版静默丢 4 字段

- **状态**: closed（107e9a9431 落地，三签齐：验收 44/44 + test-report PASS + fx-fx2 review pass）
- **立案**: 2026-12-31
- **来源**: PLAN.md P1（orchestrator 复杂度削减第一步）
- **关联**: ISSUE-79（当时只补了 nested 字段）

## 现象（2026-12-30 核实）

同名 ToolResultMemory 字段清单现存 3 份：

| 清单 | 位置 | 覆盖 |
|---|---|---|
| types.dupeToolResultMemory | types.zig:1537 | 15/15 全字段，3 个生产调用点 |
| worker_runtime.dupeToolResultMemory（私有） | worker_runtime.zig:4609 | 11/15，静默丢 review_feedback / tool_images / tool_image_handle / committed_file_presentation |
| applyToolResultMemory（浅转发） | execution_memory.zig:1254 | 8 字段，所有权转移语义，5 个调用点 |

worker 私有版服务跨线程事件克隆（worker_runtime.zig:4553 调用）。丢字段意味着 subagent/worker 路径的工具结果展示可能丢图片与 committed-file diff。是刻意窄化还是遗漏未判定——实现轮第一件事裁定。

## 修法（PLAN.md P1）

快照结构体自带 clone，字段清单只写一遍；worker 私有版收敛到共享 clone（若裁定 4 字段确属不需要，须显式写明理由并保留窄化断言）。浅转发 applyToolResultMemory 语义不同（所有权转移非 dupe），保留但加字段完整性守门。

## 红测基线（conductor 已写，commit 390517f3ce）

- types.zig "dupeToolResultMemory copies every field of ToolResultMemory"：全字段哨兵，当前绿（共享版本来就全）。
- worker_runtime.zig "tool result memory clone keeps every field, not a narrowed subset"：当前红（failed without output，窄化版丢字段后读 null panic）。

## 验收

两条哨兵测试绿 + 既有 dupe/clone/OOM 测试全绿 + 真机 worker 路径工具结果含图片/diff 展示不丢。

## 落地记录（2026-12-31）

- 裁定：遗漏非刻意（消费端证据链见 test-report 与 review.md 第 2 项）。worker 私有 dupe/free 委托 types 共享版，净删 34 行手工清单。
- 三签：conductor worktree 验收 24/24 + main 合并后 44/44 + worker_runtime 宽扫 272/272；fx-fx2 独立评审 pass（红绿亲验、free 逐字段核对、哨兵零改动、宽扫 360/360）。
- 真机口径：本改动在 worker 跨线程事件克隆路径，无直接 CLI 触发面；验证以哨兵 + OOM 扫描 + 评审员真机 --version 为准，未做 subagent 全链路真机驱动（诚实备案）。
- observation（非阻塞，评审第 7 项）：worker 侧 OOM 测试 checkToolLifecycleDupAllocationFailure 只走 authoritative_started 分支，terminal + 全字段 result_memory 的 dupe 失败路径无 checkAllAllocationFailures 覆盖（既有缺口，本次使该路径首次可能分配 tool_images/committed_file_presentation）。后续可补一个用例。
- 流程修正两笔：①任务目录 manifest.json 由 conductor 派发时预写（jev precheck 需要）；②review manifest 的 diff 基准用 reviewed_sha..review 分支，不用 impl base。
