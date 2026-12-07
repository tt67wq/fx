# ISSUE-50: AGENTS.md 会话目录布局描述与 v2 实况不符（docs）

状态: closed（已修复，AGENTS.md 段落更新为 v2 布局）
优先级: P3（docs）
来源: T-46 讨论轮反方 Q1 实测（.agents/tasks/T-46-discuss-b/proposal.md）

## 问题

AGENTS.md「Configuration and State」节写 Runtime state lives under ~/.fx/sessions/<session-id>/（session.json、background/、subagent/、logs/）。v2 实况（D45/D48，session_child_store.zig:306-308）：无侧目录，body 进 blobs/，terminal 终态外置 ~/.fx/terminal/{id}。实测本机 218 个会话目录全部只有 blobs/、lock、log.jsonl。

## 方案

更新 AGENTS.md 该段为 v2 布局；核对 session.json 描述是否仍准确（v2 用 log.jsonl）。纯文档，无代码改动。

## 验收口径

文档与 session_child_store.zig/storage.zig 实况一致；scripts/check-public-surface.sh 通过。

## 修复记录（2026-12-07）

AGENTS.md「Configuration and State」节更新：~/.fx/sessions/v2/<id>/（log.jsonl、blobs/、lock），大 body 内容寻址（D48），terminal 终态外置 ~/.fx/terminal/<id>（D45），子代理关系记父 log + relationship-index.bin。核实锚点：session_child_store.zig:10,306-308；storage.zig:449,530；collectChildren 从 log.jsonl 读（session.zig:1957）。check-public-surface.sh exit=0。
