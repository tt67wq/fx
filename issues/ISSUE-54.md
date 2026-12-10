# ISSUE-54: prompt_suggestions 对自定义 provider（auth:none 连接）永远不生效（ISSUE-51 落地偏差）

状态: open（先记录，用户 2026-12-09 拍板暂不改代码）
优先级: P2（opt-in 功能对自定义连接用户静默失效，与 ISSUE-51 口径冲突）
来源: 用户实配 prompt_suggestions.model 后 ghost text 不出现，本地排查定位

## 问题

ISSUE-51 的 ghost text 建议对自定义 OpenAI 兼容连接用户永远不触发：`maybeStartPromptSuggestion` 在请求组装前要求 `app.auth.gatewayCredential()` 非空，而该凭证只来自 AI Gateway 登录态（fx login token、AI_GATEWAY_API_KEY、fx login --api-key）。自定义连接（providers.<name>，auth:none / 自有 base_url）不产生 selected_credential，于是回合结束后静默 return，用户无任何感知。

```
src/core/app/app_session_runtime.zig:2327
    const credential = app.auth.gatewayCredential() orelse return;  // 自定义连接死在这里
```

同病：会话标题生成 `maybeStartSessionTitleGeneration`（app_session_runtime.zig:2225）是同一个 gate，自定义连接用户的 AI 标题同样静默失效。

## 证据锚点

- 门槛：`gatewayCredential()`（src/core/auth/auth_runtime.zig:1892）→ `gatewayCredentialAt`（:1917）只看 `selected_credential`；bootstrap 的 `startup.takeCredential()`（app_bootstrap_runtime.zig:451 起）只解析 gateway 三来源（stored key / fx login / env），自定义连接密钥不进 selected_credential
- 请求路径本身支持当前 provider：`prompt_suggestion.Task.run`（src/core/session/prompt_suggestion.zig）经 `app.agentStreamProvider()` 路由，模型 ID 按 ISSUE-51 使用口径走当前 provider 的裸 ID——也就是说 gate 之外没有第二道 gateway 依赖，放开 gate 后自定义连接应能工作（待实现轮验证）
- 实证（用户环境）：`fx status` → auth=configured provider、connected_providers=magpie、provider_endpoint=http://127.0.0.1:3425/v1；无 AI_GATEWAY_API_KEY，~/.fx 无 fx login 凭据；prompt_suggestions.model 已配置但无 ghost text、trace 无任何 prompt_suggestion 事件
- 静默是拍板口径（ISSUE-51「失败静默降级」），但那是「请求失败」的静默；「功能从未启动」与「配置了却不支持该 provider」是两个不同性质的问题，至少 trace 应有事件

## 讨论轮要回答的问题

1. gate 的正确形态：删掉 gatewayCredential 门槛，改为从当前 provider/连接解析凭证（auth:none 连接传空 key）？还是保留门槛、只对 gateway 用户开放本功能（那 settings_keys 的说明与 ISSUE-51 口径要改成 gateway-only）？
2. 凭证组装：Task.run 现在从 request.api_key/credential_source 构造 CredentialLease；自定义连接的 auth:none / api_key 形态怎么映射进这个 lease，复用主对话请求的同一条凭证解析路径，不自造第二份
3. title generation 同病是否同轮一起修（同一个 gate、同一套修法），还是拆开
4. 静默口径收紧：「配置了 model 但凭证缺失/不支持」是否值得一条一次性诊断（同模型同会话警告一次已有先例），避免下次再花一轮排查
5. 模型 ID 校验：config set 时 validateModel 只查格式，带连接前缀的 ID（如 magpie/deepseek-flash）要到请求时才 provider_error 静默降级——要不要在 config set 层就按当前 provider 的模型元数据预检（providers.<name>.model_metadata）

## 验收口径（若实现）

- 自定义连接（auth:none 与 api_key 两种形态）配 prompt_suggestions.model 后，回合结束出现 ghost text；回归 gateway 用户路径不劣化
- 凭证解析与主对话共用一条路径，prompt_suggestion.zig 不新增自造凭证逻辑
- 触发失败（凭证缺失/不支持）有 event=prompt_suggestion 的 unavailable trace 行，可观测

## 风险

- 凭证路径改动触碰 auth 边界：必须复用主对话解析，避免第二份密钥处理逻辑成为新攻击面
- auth:none 连接的 CredentialLease 形态（空 secret）在 stream_provider 各实现里的行为需逐 provider 验证
- 与 ISSUE-53 无冲突；若结论是不支持自定义连接，须同步改 settings_keys 描述与 ISSUE-51 使用口径，避免再误导

## 记录（2026-12-09）

- 排查中将配置值从带前缀的 magpie/deepseek-flash 修正为裸 ID deepseek/deepseek-flash（按 ISSUE-51 使用口径），修正本身不改变当前症状（gate 在前）
