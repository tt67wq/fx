# ISSUE-60: CI Linux E2E shard 1/4 mcp-stdio 批持续失败（36 测试，跨 commit 同名单）

状态: closed（根因定位并修复，2026-12-14）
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

## 根因（2026-12-14 调查轮，本地复现+wire 日志钉死）

**测试装置与产品声明脱节，产品无 bug。**

- e1c35992c（2026-11-16，ISSUE-18 修复）让 headless `fx ask` 在所有 surface 声明 form+url elicitation 能力（`cli_ask.zig:1878`），并更新了断言，但没更新 modern fixture 的期望默认值
- `mcp-modern-stdio.mjs` 的 `hasModernMetadata` 严格校验 clientCapabilities 必须等于 `FX_MCP_EXPECT_ELICITATION`（默认 none=`{}`）；mcp-stdio.test.ts 里 TUI 测试逐个传了 `expectedElicitation: "both"`，headless 测试没传
- 于是 fixture 对 server/discover 回 -32602 "Missing modern request metadata" → era detector 探测→legacy initialize（同样被拒）→再探测→`initialize_failed` → 模型收到 "MCP server 'fixture' is unavailable"
- wire 证据：3 次进程启动 × (discover+initialize)，全被拒；3.1s = 三轮握手 + 1s/2s 重连退避（`request.reconnectDelay`：1000<<attempt），70/134 落 3100-3199ms 吻合
- legacy fixture 不校验 modern metadata → legacy 变体全绿（本地实测 102ms pass），解释失败名单只含 modern 路径
- CI 近 60 个 run 无一绿，与 e1c35992c 时间点吻合

## 修复（测试侧，产品零改动）

tests/e2e/mcp-stdio.test.ts，+9/-1：
1. `createRoot` 默认 `FX_MCP_EXPECT_ELICITATION: options.expectedElicitation ?? "both"`（根修，显式传值仍覆盖）
2. workspace-ask 测试的 `${WORKSPACE_...}` env 块补 `FX_MCP_EXPECT_ELICITATION: "both"`
3. top-level mcp add 测试的 env 对象 + `--env` 旗标各补一行

## 验证

- 修前本地单测复现同断言同 3.1s；修后该测试 91ms pass
- 修后全文件 `FX_SOUND=0 bun test mcp-stdio.test.ts`：**108 tests，108 pass 0 fail**（172s，含全部 36 个 CI 失败测试）
- 二分定位法：先 per-test 加 both 验证假设（91ms pass），再收敛为 createRoot 根修+两个漏网 env 路径

## 诚实口径

- CI 精确 commit 验证待 push 后确认（本地全文件绿是强证据，CI Linux 是权威门）
- 3.1s 的精确构成（哪轮退避计入）未逐毫秒核对，但 1s+2s 退避+三轮快速拒绝的量级吻合
