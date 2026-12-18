# ISSUE-64: MCP 目录中途变更击穿稳定前缀缓存

状态: closed（方案 B 已实现并验证，归档）
优先级: P2（影响缓存命中率与 token 成本，非正确性 bug）
来源: MiniMax Code 论文精读（arXiv 2612.13801 §3.4 Prefix Freeze）对照 fx 源码验证

## 问题

MCP 服务器目录 `<mcp_servers>` 被放进稳定缓存前缀，但每回合从当前快照重渲染。MCP 可用性中途变化会改写前缀内的目录字节，导致击穿点之后的整段对话历史按未缓存输入重算。

论文口径：150k 上下文、缓存权重 α_c=0.2 下，一次前缀 miss 约等于一个缓存回合输入成本的 4 倍。fx 新二进制缓存命中当前 47–56%，此缺口是潜在拉低因素之一。

## 证据链（已核源码）

1. 目录注入稳定前缀：`appendStaticContextMessage`（src/core/app/app_agent_runtime.zig:1019）把 `mcp_model_catalog.render(snapshot).text` 作为 system 消息追加；它经 `deps.append_static_context` 在 `appendStablePromptContext`（src/core/agent/runtime/orchestrator.zig:6332）内调用，落在第二个 `markCacheBreakpoint`（:6358）之前，即稳定缓存前缀内。
2. 目录每回合重渲染、字节随可用性变：`render` 输出含 `state=`/`tools=`/`loaded=`（src/core/mcp/model_catalog.zig，测试 render exposes sorted server summaries 钉死格式）。
3. 无窗口冻结：baseline 每回合更新（`replaceModelCatalogBaselineLocked`，src/core/app/app_mcp_runtime.zig:1234），`updateModelCatalogBaseline`（:1192）只跳过 discovering 态，没有「compaction 窗口内冻结目录」约束。
4. 变更触发：discovering→ready、authentication_required→ready、failed→ready、服务器增删都会改目录字节。change_notice 虽也追加（:1023），但目录本体已先变，notice 救不回前缀。
5. 模型与实现不符：tests/tla/prompt_context/PromptCache.tla 把 mcp 块建模为常量 `Block("mcp", "p")`（:160），变更走 carrier note（userc/asstc 追加消息）——这正是论文式理想设计，但实现并未冻结目录字节。模型假设了冻结，代码没做。

## 论文方案（Prefix Freeze）

每个 compaction 窗口内冻结 inline 声明与 deferred 目录字节不变；中途工具变更只作为 user-message 通知追加在缓存前缀之后；被移除工具返回 unavailable 通知而非删列表；窗口到下次 compaction 结束（那时本就要重写历史），下回合再重新规划。

## 候选方案（待讨论轮裁决）

- A. 窗口冻结目录：compaction 窗口内固定 `<mcp_servers>` 字节，可用性变更只走 change_notice 追加在前缀之后；下次 compaction 再刷新。需把目录快照与 compaction 窗口绑定。
- B. 目录移出稳定前缀：把 `<mcp_servers>` 放到 cache_breakpoint 之后（per-turn 区），变更天然不破前缀；代价是目录本身每回合未缓存（但目录小，≤4KB，远小于整段历史重算）。
- C. 仅冻结 state 字段：目录里只保留 name+tool_count 等稳定字段进前缀，易变的 state/loaded 移到 notice。折中。

倾向 B 或 A：B 改动最小且符合「小目录未缓存 << 整段历史重算」的成本账；A 最贴论文但需窗口生命周期管理。

## 验收口径

- 红测：构造 MCP 可用性中途变化（如 auth_required→ready），断言变化后请求的稳定前缀字节与变化前一致（A）或目录不在缓存前缀内（B）。
- TLA+：更新 PromptCache.tla 使 mcp 块可变并加「变更不击穿稳定前缀」不变量，跑 check.sh 绿。
- 真机：起一个会中途就绪的 MCP 服务器，FX_TRACE 观察变化前后 cached_tokens 不塌方。
- 既有 prompt_context 全部 cfg 绿。

## 备注

- 本 issue 由论文精读触发，静态验证已确认击穿路径；未跑真机复现（需可控中途就绪的 MCP fixture）。
- 与 ISSUE-62（codemode 人体工学）无关；与缓存命中统计相关。

## 修复记录（方案 B，已实现）

用户拍板按 B 做：把 `<mcp_servers>` 目录从稳定缓存前缀移到 per-turn transient overlay（cache breakpoint 之后）。中途可用性变更天然不再改写前缀字节；目录本身每回合未缓存，但 ≤4KB，远小于整段历史重算的成本。

改动：
- src/core/app/app_agent_runtime.zig：MCP render 块从 appendStaticContextMessage 移到 appendTransientRuntimeContextMessage（TUI 路径）。
- src/core/cli/cli_ask.zig：同样从 appendStaticContext 移到 appendRuntimeContext（ask 路径）。
- tests/tla/prompt_context/PromptCache.tla：新增 mcpchange 事件 + mcpChanged 字段 + Mutation mcp_in_prefix + 不变量 McpChangeKeepsStable（目录变更不得缩短稳定前缀）。
- tests/tla/prompt_context/mcp-change.cfg（正例，须 no error）+ mutant-mcp-in-prefix.cfg（反例，须违反 McpChangeKeepsStable）；check.sh 收录两者。
- tests/e2e/mcp-verbs.test.ts：新增真机 e2e「the MCP catalog rides after the cached stable prefix (ISSUE-64)」，用 anthropic 模型产生 cacheControl marker，断言目录消息索引 > 最后一个 breakpoint 索引。

验证（全部本机亲跑）：
- 红测先行：新单测「keeps the MCP catalog out of the cached stable prefix (ISSUE-64)」改前 FAIL、改后 PASS。
- app_agent_runtime 52/52、cli_ask 28/28 窄测试绿（含更新的 3+2 个旧位置断言）。
- TLA+ check.sh 全量 45 cfg：正例全 no error，反例全按预期违反；mcp-change no error、mutant-mcp-in-prefix 违反 McpChangeKeepsStable；现有模型无回归。
- zig build 成功；真机 e2e 通过（catalog 在最后一个 cache breakpoint 之后）。
- 全量 mcp-verbs.test.ts 25/25 绿，EXIT=0。

口径说明：本修复保证目录不在缓存前缀内（结构性），未跑「中途就绪 MCP fixture 观察 cached_tokens 不塌方」的端到端计量（需可控中途就绪 fixture）；结构保证已由 TLA+ 反例 + 真机 e2e 钉死。CI Linux 全量为权威门。
