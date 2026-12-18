# ISSUE-61: 补全 reasoning_tokens 解析，usage 不再丢弃思考 token

状态: open（待实现，根因已钉死，有现成模板）
优先级: P1（最高性价比：约 10 行，下游多处依赖）
来源: 2026-12-18 近 7 天 session 演进点挖掘（排名第 1）

## 问题

deepseek-flash 实际返回 reasoning_tokens=12，但 fx 全部丢弃。session 里 20787 条 usage 事件的 reasoning_tokens 字段全是 null。

根因：src/gateway/chat_completions_protocol.zig:869 的 accept_usage 只解析 prompt、completion、cached 三个字段，没读 completion_tokens_details.reasoning_tokens。

## 影响

- thinking 命中率统计失真（reasoning 全 null，pacer 思考计数排除 reasoning）。
- ISSUE-55 重开条件①（reasoning 命中率 ≥30%）无法准确测量。
- 任何依赖 reasoning_tokens 的下游分析都是瞎子。

## 方案

照抄 cached_tokens 那次修复（commit 071fd5eb0）的模式：在 accept_usage 加 completion_tokens_details.reasoning_tokens 的解析与合并，镜像 cached_token_count 的处理。约 10 行。

## 验收

- 红测先行：构造带 reasoning_tokens 的 usage fixture，断言解析后字段非 null。
- 真机验证：fx ask 走 deepseek-flash，session usage 事件 reasoning_tokens 非 null。
- 窄跑相关测试绿 + CI Linux 全量绿。

## 备注

- 模板 commit 071fd5eb0（cached_tokens 解析补全）已验证可行。
- magpie 可能剥掉 reasoning_efforts（上游 #9896），qwen4-max thinking 经 fx 当前 OFF；本修复独立于该问题，修的是 fx 侧解析。
