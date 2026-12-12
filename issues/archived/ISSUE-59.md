# ISSUE-59: eval 请求级录制回放，让 agent 行为 eval 无 key 进 CI

状态: closed（won't fix，T-59 讨论轮裁决不做，替代小修待用户拍板）
优先级: P2（CI 覆盖缺口，非用户可见 bug）
来源: 2026-12-12 读 MakiLoop/hello-agent-memory（memlab labs/memlab/llm.py 的录制回放机制）

## 问题

tests/evals 22 个 eval 文件全依赖真实模型（eval-helpers.ts:553 要 AI_GATEWAY_API_KEY），CI 完全不跑（ci.yml 中 tests/evals 出现 0 次）。agent 行为回归（工具选择、文件操作、权限路径）没有确定性 CI 覆盖。fx 已有 fxtape 但只录终端字节，不录模型请求，帮不上 eval。

## 借鉴机制（memlab llm.py，已读源码核实）

- 录制：真实跑一遍，把每次模型请求（messages + tools + json 标志）序列化取 SHA-256 作 key，回复存 recordings/*.json
- 回放：代码路径与真实完全相同，只是模型回复按 key 查表；同一请求重复出现按录制顺序依次返回
- 防漂移：请求 key 查不到就明确报错「数据或提示词被改过」，不静默降级
- 录制保护：运行失败不覆盖旧录制（atexit 守卫）

## 方案方向（讨论轮可推翻）

**倾向：本地回放 provider（HTTP fixture server），fx 二进制零改动。**

- fx 的 custom provider 已支持 openai-chat-completions + base_url + auth:none（config_runtime.zig:4542 有现成形态）
- eval-helpers.ts 的 createEvalHome（:128）已写隔离 settings.json；加一个 provider 指向 http://127.0.0.1:<port>/v1 即可把 fx 的全部模型请求引到本地 fixture server
- fixture server 用 Bun.serve 写在 tests/evals/ 下（仿 tests/e2e/fixtures/mcp-modern-http.ts 的先例），实现 chat/completions 的 SSE 流式回复
- key 口径待定：整请求 SHA-256 最严格但最脆（system prompt 里带 cwd/日期就永远 miss）；候选是「最后一条 user 消息 + 工具结果序列」或规范化后哈希。这是讨论轮核心问题
- 录制模式：FX_EVAL_RECORD=1 时 fixture server 转发真实上游并录 SSE 回复；回放模式查表
- 与 memlab 的差异：memlab 是进程内函数调用层拦截，fx 是黑盒二进制，只能在 HTTP 边界拦——好处是 fx 零改动、走完整网关/流式/重试路径，坏处是 SSE 分帧要规范化后再入 key

## 讨论轮要回答的问题

1. key 规范化口径：哪些字段入 hash（messages 全量？剥离 system prompt 中的 cwd/时间戳？tools 定义变了算不算漂移）；重复请求的顺序语义
2. 覆盖面：22 个 eval 全录还是先挑确定性强的子集（create-file/edit-file/crud-api 类）；模型质量类 eval（agent-quality-ab/matrix）是否明确排除
3. SSE 录制粒度：按完整回复录（回放时重新分帧）还是按原始 chunk 录；重试/超时路径要不要覆盖
4. 录制里的敏感信息：真实回复可能含路径/密钥回显，入库前的脱敏口径（check-public-surface 会拦个人路径）
5. CI 接线：进现有 ci.yml 哪个 job；录制文件的体积预算与更新流程（谁负责重录）
6. 与 TLA+ 驱动哲学的关系：这是「真实代码路径 + 可控输入」的又一实例，是否复用 tests/tla/drivers/lib 的基建
7. 反方必答题：现有 e2e 已覆盖多少 agent 行为？此机制的边际收益是否撑得起录制维护成本（提示词一改就要重录全部）

## 验收门（若裁决做）

- 至少 3 个现有 eval 在无 AI_GATEWAY_API_KEY 环境下回放通过，且与真实跑结论一致
- 改提示词后回放明确报错（防漂移门），不静默通过
- 录制文件过 check-public-surface
- CI 在 Linux 无 key runner 上跑通回放子集

## 参考

- /tmp/ham-read/labs/memlab/llm.py（SHA-256 key :53，回放查表 :195，模式选择 :202-213）
- 报告页 hello-agent-memory-fx-20261212-111608.html


## 裁决（2026-12-12，T-59 讨论轮）

反方胜，不做。裁决书 .agents/tasks/T-59-ruling.md，双提案 9fa53aeae / 8248e0117。

- 真实新增覆盖 0/22：9 个 DET 已被 e2e 同路径覆盖（fake gateway 58 文件在用）、10 个质量类回放无法评判、date-awareness 回放必 fail（断言运行日 vs 录制日）、eval-helpers.test.ts 本就 keyless
- key 两难：不剥易变字段跨运行 100% miss；剥掉 date/git 后防漂移门对最该报警处失明（假绿门）
- 维护税：tools.zig 30 天 23 commits（13 次 wording，conductor 独立复算一致），默认工具描述进每条请求，每次改动作废全部录制
- 替代已存在：startFakeGateway 就是手写脚本版 fixture server；缺口用 e2e 请求体断言补更便宜

前提修正：需模型的是 21 个不是 22；「fx 没有请求级 fixture」不成立。

可选替代（待拍板）：A. eval-helpers.test.ts 进 CI（~10 行）；B. date 注入/路由规则 2 个 e2e 断言（~80-200 行）；C. 不做。

重开条件：①e2e 全绿但 live 行为回归的真实事故且回放能捕获 ②DET eval ≥50 且有人认领重录 ③工具描述 churn ≤2 次/月连续两月 + key 命中率实测。正方设计（SSE 最小序列/规范化算法/sanitizer 盲区）存档 9fa53aeae 重开可用。
