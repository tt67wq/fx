# ISSUE-46: FreeHand 借鉴点评估与收纳

状态: closed（讨论轮完毕，裁决已出，有价值者已收纳为 ISSUE-47/48/49/50）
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

## 裁决记录（2026-12-07，详见 .agents/tasks/T-46-ruling.md）

| 候选 | 裁决 | 去向 |
|---|---|---|
| 1 每回合模型侧状态行 | 立项实现候选 | ISSUE-47（P2，待用户拍板） |
| 2 截断保两端 | 主路径已对齐；MCP 无存储回退面小缺口 | ISSUE-48（P3，~10 行可选） |
| 3 trace 物理分离 | 否决隔离（频率 0.46% 良性、chmod 已就位、隔离破坏 resume/replay/Ctrl+O；FreeHand trace 只是被动不注入非访问边界） | 审计基线留档 T-46-discuss-b proposal |
| 4 模型自管上下文 | 缓做偏否决（可编辑 transcript 拆掉权限 reviewer 证据链，架构级不兼容） | 重开条件三条见裁决书第四节 |
| 新 trust 门控 | 低优先，测量先行 | ISSUE-49（P3） |
| 新 AGENTS.md v2 布局文档修正 | docs 级 | ISSUE-50（P3） |
| description 人话字段 | 否决（审批场景社会工程面） | 不立项 |
| nohup detach / lossless trace | fx 已覆盖/更强等价物 | 不立项 |

整体前提：FreeHand +5.1/-49% 证据不可外推 fx（容器一次性任务/仅前沿模型/工具面承载权限契约）。存活候选仅 1、2。

统计复核：conductor 独立重扫 218 个 log.jsonl，25 会话含 fx/sessions 字样 721 行，22 会话有压缩事件，与反方报告一致（718 vs 721 差 3 行属分类口径）。
