# ISSUE-49: 项目指令 trust 门控评估（FreeHand 漏点候选）

状态: open（测量先行，未立项实现）
优先级: P3
来源: T-46 讨论轮反方 Q7（.agents/tasks/T-46-discuss-b/proposal.md）

## 问题

FreeHand 首次进文件夹先问 trust，未信任则 AGENTS.md/CLAUDE.md/项目 skills 不进首条消息（server.py:703-708）。fx 无条件读项目指令（workspace/context_contract.zig:96 起，无 trust 门控），是真实注入面。

## 已有缓解（反方核实）

reviewer 把仓库文本永不当 authority；.fx.json 只收 repo-safe 字段。收益是「少一次注入机会」，成本是每个新文件夹一次交互摩擦+信任状态持久化。

## 下一步（测量先行，同 ISSUE-42/44 口径）

立项实现前先统计「项目指令里出现注入式文本」的真实频率。频率不足则归档。注意统计管道先自证能测到（ISSUE-45 教训）。

## 2026-12-12 状态

测量仍未跑（需先自证统计管道能测到注入式文本，ISSUE-45 教训）。维持 open 测量先行；与 ISSUE-51 接受率埋点、ISSUE-55 命中率复查可合并进下一轮 session 分析。
