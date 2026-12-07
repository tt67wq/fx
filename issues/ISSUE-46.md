# ISSUE-46: FreeHand 借鉴点评估与收纳

状态: open（讨论轮进行中）
优先级: P2（优化机会，非缺陷）
来源: 用户要求读 microsoft/FreeHand 后评估可取思想用于 fx（2026-12-07）

## 背景

FreeHand（github.com/microsoft/FreeHand，MIT，alpha）是微软研究院极简 agent harness：202 词系统提示 + 单 bash 工具 + 模型可编辑的 transcript.json。论文证据：5 基准 × 3 前沿模型 11 设置全胜第一方 harness（+5.1 分 / -49% 成本），但弱模型反转。本地克隆 /tmp/freehand-read（commit 608160a）。

conductor 初评四个候选借鉴点（详见报告页 freehand-fx-20261207-174940.html）：

1. **每回合模型侧上下文状态行**：FreeHand 每回合追加 turn/context tokens/cost/elapsed 一行给模型（runtime/agent.py:1590-1596）。fx 现状上下文压力只通知用户（orchestrator.zig:6376 nudge），模型无占用信号。候选落法：pending_context_notes 通道（orchestrator.zig:7123/7165）注入 context_note，估 30-60 行。
2. **工具输出截断保两端+全量指路**：FreeHand truncate_middle（agent.py:540-548）。fx codemode 已对齐（head+tail+句柄），需核对 run_command 顶层/grep_files/MCP 结果面。
3. **call trace 与模型可见上下文物理分离**：FreeHand trace 放模型找不到的目录外（calltrace.py:3,38）。fx 模型有 bash 全权限，~/.fx/sessions/ 可读；压缩丢弃原文与 review 未脱敏摘录是否可被读回，需审计。
4. **模型自管上下文（transcript 编辑采纳）**：架构级大改，FreeHand 证据只覆盖前沿模型，初判缓做。

## 本轮目标

worker 讨论验证/否决各候选，把有价值的收纳为独立 issue（含证据锚点、改动量级、验收口径），无价值的写明否决理由。不写产品代码。

## 裁决记录

（讨论轮收齐后由 conductor 填写）
