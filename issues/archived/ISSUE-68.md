# ISSUE-68: 规则文件变更增量通知（借鉴上游 rule_updates + sent_rules）

状态: closed（三步全部落地：rule_updates 纯模块 + sent_rules 记账 + orchestrator 接线与持久化，三签齐合入 main）
优先级: P1（保 prompt cache + 规则时效性，纯逻辑模块好搬）
来源: 2026-12-18 官方 fx 更新盘点（upstream/main @ 1efd2117）；上游提交 "Keep project and folder rules after compaction"（2026-12-16）及 rule_updates 模块
关联: ISSUE-64（MCP catalog 移出稳定前缀，同方向：别破前缀缓存）

## 问题

会话中途用户改了 AGENTS.md / 文件夹规则，模型手里还是旧副本：要么不知道（继续按旧规则干活），要么整份重发进 system prompt（破稳定前缀，prompt cache 全失效）。压缩后更糟：旧规则随被压缩的 turn 一起消失。

## 上游做法（证据锚点）

- `git show upstream/main:src/core/rule_updates/rule_updates.zig`（168 行，纯函数无 I/O）：
  - `check(held, current_stamp)` → keep / read / deleted；
  - `planAfterRead(arena, held, stamp, text)` → none / diff / whole：行级 diff（公共首尾行裁剪，`@@ line N @@` + ±行），diff 长度 ×2 ≥ 全文时直接发全文。
- `git show upstream/main:src/core/agent/runtime/sent_rules.zig`（304 行）：记每个规则文件已投递副本（path/stamp/text/sha），resume 后同副本续用（上游 D93，PromptCache.tla closed_edit）。
- 投递走 orchestrator `queueRuleUpdates`（upstream orchestrator.zig:5054）→ context_note，带 `replaced_rules_preface`（"The rules below replace the earlier copy from the same file."）。
- 本地已有对接点：orchestrator.zig:2761 已有 `replaced_rules_preface`，context_note 通道 20 处使用；缺 SentRules 记账和 queueRuleUpdates 这一环（grep 零命中）。

## 方案

1. 移植 rule_updates.zig（纯逻辑 + 自带测试，含 applyHunk 往返律测试）。
2. 移植 sent_rules.zig 记账，挂在会话持久化上（resume 后副本不丢）。
3. orchestrator 每轮 check → 变更经 context_note 投递 diff/全文，替换语义用现有 preface。
4. 压缩路径核对：summarize.zig 已保 rules 条目逐字保留（:176/:235），补上「压缩后重注入仍生效规则」的上游语义（上游测试 "a third compaction keeps one summary, the rules, status and open entries still in force"）。

## 验收

- 红测：中途改 AGENTS.md，下一轮请求含 diff note 且 system prompt 不变（前缀稳定）。
- diff 超全文一半时发全文；文件删除时通知模型。
- resume 后不重发未变规则。
- 窄跑 rule_updates/orchestrator 测试绿 + 真机改一次 AGENTS.md 驱动验证。

## 备注

- 上游 D 编号引用（D93/D106）落地时改写为本仓 issue 引用。
- 改动量预估 ~500 行（两模块）+ orchestrator 接线；可拆两步：先 rule_updates 纯模块，再接线。

## 落地记录

### 第一步：rule_updates 纯模块（2026-12-18，conductor 开团）

- 红测先行 commit 6c66c5aea（类型+5测试，函数体缺席编译红），实现 commit 210816d8f（+71 行，模块体与上游逐字节相等），均已合入 main 推双远端。
- conductor 派发：fx-pi1（qwen4-max）实现，fx-pi2（MiniMax-M4）独立评审。三签齐：验收 exit 0 带计数（check 25/25、planAfterRead 27/27、lineDiff 25/25）、vacuity 探针恰 1 测试红、review pass sha 匹配（评审独立复跑含 20000 次 applyHunk 往返律）。
- worker tab/worktree/分支已清理。任务包 .agents/tasks/T-68-impl、T-68-review（不入 git）。
- 本次是 conductor 技能修复后（REX_BLOCK 闸门）首次完整开团跑通。

### 第二步上半：sent_rules 记账（2026-12-19，conductor 开团）

- 红测先行 commit 6814e5aed（契约类型 +73/+65 行进 context_contract/types，SentRules 类型+3测试方法体缺席编译红），实现 commit 693b9839d（+196 行，归一化后与上游逐字节相等），合入 main 推双远端。
- fx-pi1（qwen4-max）实现，fx-pi2（MiniMax-M4）独立评审 pass sha 匹配；评审独立隔离缓存复跑、内存所有权 scratch 探针、checkAllAllocationFailures 覆盖核验。vacuity 探针（删 seeded 重置）恰 1 测试红。
- worker 全清。任务包 T-68b-impl / T-68b-review。

### 第二步下半：orchestrator 接线 + 持久化（2026-12-19，conductor 开团 T-68c）

- 红测先行 commit 018a10aad（selectDefaultRuleUpdates 缺席编译红 EXIT=1），实现 commit 1c726b3ee（+2063/-66，11 文件），ff 合入 main 推双远端。
- 范围：context_contract 移植 selectDefaultRuleUpdates/RuleUpdates/读策略门（+913）；runtime/agent.zig sent_rules 字段 + restoreSentRules（+144）；orchestrator queueRuleUpdates/checkRuleFiles/heldForCheck/snapshotCoversUpdate/removeCoveredUpdate/keepSentRules/appendProjectRules 等接线（+760）；session codec/event/log/adapter/v1_conversion sent_rules 序列化端口（schema v13，旧 v12 记录向后兼容）；tool_flow 两 D93 测试更新到 turn-start 投递语义（断言严格更强，加 exact-once count==1）。
- fx-pi1（qwen4-max）实现，fx-pi2（MiniMax-M4）独立评审 pass sha=1c726b3ee。三签齐：impl 全量 10150 pass/1 fail（唯一失败 history_snapshot 预存 flake）、conductor 真机亲跑 14 断言 ALL PASS + clean base 1b7d193e5 独立复现 history_snapshot/command_runner 两个本地环境 flake 证实预存、review 8 项全过（独立构建二进制真机复核 + vacuity 双探针 + schema v13 兼容详核 + fmt/boundary/public-surface EXIT=0）。
- ownership 两次裁决扩展：src/core/session/*（codec 端口必需否则 resume 验收不成立）+ runtime/tests/tool_flow.zig（D93 测试随语义更新，上游等价测试同改）。
- EXIT=0 门口径：history_snapshot verify/cursor/watermark + command_runner CancelNearDeadline 两个「failed without output」是本地 macOS 环境性 flake（O40/O94/S114/S115），clean base 独立复现证实预存且不在 11 改动文件内，按契约 carve-out 放行；CI Linux 全量是权威门。
- worker tab/worktree/分支已清理。任务包 T-68c-impl / T-68c-review（不入 git）。
