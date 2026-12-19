# ISSUE-69: provider 原生压缩接线（借鉴上游 compact_with_provider VTable）

状态: deferred（讨论轮裁决挂起，触发前提当前结构性零；重开条件见下）
优先级: P2（省一次总结调用 + 保 reasoning 绑定；依赖面比 67/68 大）
来源: 2026-12-18 官方 fx 更新盘点（upstream/main @ 1efd2117）；v0.0.18 "provider 写压缩块，fx 保最新 4 turn 不变"
关联: ISSUE-67（同属 compactor 演进）；ISSUE-61（reasoning token 解析，已做）

## 问题

本地压缩全靠 fx 自己调模型写摘要：多花一次调用、摘要丢 reasoning 签名。对 Anthropic/OpenAI 这类 provider 原生支持 compaction 的模型，上游让 provider 自己写压缩块（encryptedContent），fx 原样回放，reasoning 绑定不破。

## 现状与缺口（证据锚点）

本地已有：
- `types.ProviderReplay`（types.zig:1614）+ gateway 回放往返（vercel_protocol.zig:945 起）——reasoning parts 的底座在。
- compactor 前门架构（model.zig:24 ModelCaller / :36 VTable）与上游同构。

本地缺（grep 零命中）：
- `model_capabilities.ProviderCompaction` 枚举 + `vercel_model_policy.providerCompaction(model)`（本地 policy 文件仅 121 行，上游 :58 有此函数）。
- `types.ProviderReplay.openai_compaction_kind`（上游 types.zig:2848）及 client.zig 对 compaction 块的流解析（上游 :4180 replayed_custom_kinds、:6450 compaction finish reason）。
- compactor/model.zig VTable 的 `compact_with_provider`/`binds_reasoning` 可选指针 + `ProviderCall`/`ProviderReply` 类型（上游 model.zig:52-105）。
- text_completion.zig `compactWithProvider` 实现（上游 :473）与 compactor.zig 的 bindsReasoning 分支（上游 :281-297）。

## 上游关键语义（搬运时不得丢）

- VTable 新指针可 null：provider 不支持时走现有自摘要路径，完全向后兼容。
- `bindsReasoning()` 为真（provider 能压缩）时，fx 自己的 summary 不保留其后任何 turn——reasoning 只在原始前缀后有效。
- ProviderCall.older 必须精确等于 agent 即将发送请求的起点，provider 才能续用缓存。
- 压缩块作为 ProviderReplay 持久化，resume 后原样回放。

## 方案（分两步）

1. gateway 步：ProviderCompaction 能力表 + providerCompaction() + compaction 块流解析/回放（对照上游 vercel_model_policy / client.zig / types.zig 差异移植）。
2. compactor 步：VTable 扩展 + ProviderCall/ProviderReply + text_completion 接线 + bindsReasoning 保留策略。

## 讨论轮要回答的问题

1. 本地主力走 magpie 代理的 deepseek/qwen 系：providerCompaction 表覆盖不到时此功能是否长期空转？值不值得为 gateway 直连场景做？
2. 与本地 kept_percent=40 保留策略的互动：bindsReasoning 分支会改变 kept turns 语义，tests/tla 压缩模型要不要同步改？
3. magpie 代理会不会透传 openai.compaction 自定义事件？不透传则只对直连生效，需在能力表里按连接区分。

## 验收

- 红测：支持压缩的 fake provider 返回块，compactor 走 provider 路径且不调自摘要；不支持的 provider 走旧路径（回归）。
- resume 后压缩块回放不变形。
- 窄跑 compactor + gateway 测试绿 + 真机（fake gateway fixture 参照上游 tests/e2e/fixtures/provider-compaction/）驱动一次。

## 备注

- 改动量预估 ~270 行 compactor 侧 + gateway 侧数百行；建议 67/68 落地后再启动。

## 讨论轮裁决（2026-12-19，T-69-ruling）

**挂起 defer，不实现、不降级占位。** 正方 fx-pi1 与反方 fx-pi2 共识：当前 magpie 工作流零收益，改动量被低估约 3.5 倍。不是 won't fix（功能在直连 Gateway + claude≥4.6/gpt≥6 下真有价值），不是值得做（收益侧结构性恒零）。

### 颠覆本 issue 前提的关键发现

- **上游没有厂商直连压缩路径**：text_completion.zig:457/:476 用 if (self.provider == .gateway) 单一硬门，只有 fx gateway provider（Vercel AI Gateway）才压缩。configured 连接一律被挡。issue「gateway 直连场景」应理解为 fx gateway provider 非厂商原生 API。
- **本地 configured_provider.zig:34 Protocol 枚举只有 openai-chat-completions**，「直连 Anthropic」根本无法表达。
- **上游不按连接区分能力表**，provider 身份一刀切。issue 提议的「按连接区分」复杂度多余。
- 三重硬零：provider 门 + Protocol 无法表达直连 + magpie 7 模型对 providerCompaction/bindsReasoningAnyForm 全 null/false。
- **magpie 不透传 openai.compaction（反方实测）**：响应侧 18/18 chat.completion.chunk 零 custom；请求侧 Anthropic context_management 真实字段静默丢弃。

### 改动量校准

基线提交 3b0043df0d 单笔 46 文件 +2676/-47（src +957/-46）；严格 11 笔累计 src +2461/-197 + tests +2455 + 新建 tests/tla/compaction/（53 文件 131KB + 45 cfg）+ checkpoint schema 变更。issue ~270+数百低估 3.5 倍。TLA 不需改既有 prompt_context/cache_warming（完全没建模压缩保留），成本 100% 新建目录。

### 否决两个次优选项

- 降级占位（只做能力表）：无消费者死代码 + 上游漂移成本。
- 只搬 binds_reasoning_fn：纯回归，保留 turn 40%/4 → 0 却无 provider 压缩能力。

### 重开条件（任一成立即重开，具体可测）

1. 本仓 Protocol 枚举扩容使直连 Anthropic Messages/OpenAI Responses 可表达（成员数 > 1）。
2. 用户实际配置 .gateway provider（settings.json provider=gateway + 凭据）。当前唯一绕过 provider 硬门的路径。
3. 会话出现 claude≥4.6/gpt≥6 reply（provider_replay.source.model 命中 bindsReasoningAnyForm ≥ 1）。同时是回归预警。
4. reasoning 签名丢失可测伤害（≥1 次 provider 因签名失效拒请求，或 reasoning_details[].signature 真实产出）。

观察口径：/trace 或 session 分析数 kept turn 中持有 bound-reasoning reply 的次数，当前基线应为 0。

详见 .agents/tasks/T-69-ruling.md + 双 proposal。

