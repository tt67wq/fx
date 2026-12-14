# ISSUE-60: CI Linux E2E shard 1/4 mcp-stdio 批持续失败（36 测试，跨 commit 同名单）

状态: open（立案待查，2026-12-14）
优先级: P1（CI 主门持续红，遮蔽新回归信号）
来源: cached_tokens 小修（071fd5eb0）CI 核对时发现存量失败，用户拍板立案

## 现象（证据全部来自 gh run 日志，2026-12-14 采集）

- 失败集中在 tests/e2e/mcp-stdio.test.ts（含 "modern MCP stdio compatibility" / "MCP stdio servers" / "fx mcp call" 三个 describe），shard 1/4
- **36 个唯一失败测试，跨 3 个 commit 名单完全一致**（diff 为空，亲核）：
  - ed6e42f8e run 48987472467（12-12）
  - 8450d650a run 49190512469（12-14）
  - 071fd5eb0 run 49228145006（12-14）
  - 更早 74b10146b run 48927625575、fd50e8ff3 run 48918268256 也是 failure（未逐一 diff 名单）
- 每测试重试一次仍失败（134 行 fail = 36 唯一 × 重试 + 少量），非 flaky-on-retry
- **70/134 次失败耗时整齐落在 3100-3199ms**，疑似某处 3s 超时统一触发
- 失败断言形态：期望 fake gateway 请求体含 "MODERN_MCP_TOOL_RESULT:hello"，实际请求里没有工具结果——即 stdio 工具调用根本没完成/没发生，不是断言文案问题

## 已排除

- 非近期改动引入：三个 commit 改动面（CI job 新增/issue 归档/cached_tokens 解析）均不触碰 MCP stdio 路径
- 非 flaky：重试同样失败，跨两天名单稳定

## 环境线索

- 本地 macOS 跑同文件同样挂起（bun test 进程 0% CPU 停滞，两次复现，须 pkill），与 CI Linux 失败可能同根因也可能两回事——未定
- CI 上其他 MCP 门全绿：E2E (MCP conformance) success、TLA+ fx mcp call success——坏的是 stdio 集成路径不是协议引擎单测

## 待查（下一步）

1. 读 shard 1/4 日志里第一个失败前的 server spawn 记录：fixture mcp-modern-stdio.mjs 是否启动成功、握手是否完成
2. 3100ms 整齐超时对应哪个常量（grep 3_000 / 3000 in mcp host / e2e helpers）
3. CI runner Bun 1.3.14 spawn stdio 行为；对比 last green run（需回溯更早 run 找 shard 1/4 最后绿的 commit，二分定位引入点）
4. 本地挂起用 FX_TRACE=1 抓一份，确认与 CI 是否同根因

## 验收口径

- 定位根因并修复，或证明纯 CI 环境问题并给出隔离方案
- shard 1/4 在修复 commit 上全绿（含重试零警告）
- 若二分发现是某次合入引入，按 AGENTS.md 流程最小修复
