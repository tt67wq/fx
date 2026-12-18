# ISSUE-69: provider 原生压缩接线（借鉴上游 compact_with_provider VTable）

状态: open（演进点记录，需先讨论 gateway 侧缺口）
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
