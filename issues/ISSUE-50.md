# ISSUE-50: AGENTS.md 会话目录布局描述与 v2 实况不符（docs）

状态: open
优先级: P3（docs）
来源: T-46 讨论轮反方 Q1 实测（.agents/tasks/T-46-discuss-b/proposal.md）

## 问题

AGENTS.md「Configuration and State」节写 Runtime state lives under ~/.fx/sessions/<session-id>/（session.json、background/、subagent/、logs/）。v2 实况（D45/D48，session_child_store.zig:306-308）：无侧目录，body 进 blobs/，terminal 终态外置 ~/.fx/terminal/{id}。实测本机 218 个会话目录全部只有 blobs/、lock、log.jsonl。

## 方案

更新 AGENTS.md 该段为 v2 布局；核对 session.json 描述是否仍准确（v2 用 log.jsonl）。纯文档，无代码改动。

## 验收口径

文档与 session_child_store.zig/storage.zig 实况一致；scripts/check-public-surface.sh 通过。
