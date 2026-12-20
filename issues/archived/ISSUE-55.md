# ISSUE-55: TUI 展示模型 thinking/reasoning 过程

状态：closed（最小版已落地，2026-12-20）

2026-12-12 复查：reasoning 命中率 167/1516 ≈ 11%（7 天窗，回放含 reasoning 的 assistant 条数口径），未到 30% 重开线。qwen4-max thinking 已开启（ISSUE-56），新样本会继续涨，下周再统计。
优先级: P2（用户可感知功能，建议 opt-in 默认关）
来源: 用户需求「我想看到 think 过程」

## 问题

reasoning 内容已经流过 fx 的全链路，但用户看不到：协议层解析了 reasoning 字段、agent 运行时有 reasoning_delta 事件，而 UI 不渲染、会话日志不持久化。界面上唯一的「thinking」是 pacer 状态行（转圈文案），不是模型真实的思考内容。

用户当前走 deepseek 系模型（本地 magpie 代理），deepseek-reasoner 类模型会输出 reasoning_content，有真实使用场景。

## 证据锚点（现状）

- 协议层已解析：`reasoning_fields = { "reasoning", "reasoning_content" }`（src/gateway/chat_completions_protocol.zig:305）；:1100 起把 reasoning 收进 provider_state_json——用途是多步 tool loop 的回放往返，不是展示
- 事件已流通：`reasoning_delta`（src/core/agent/stream_provider.zig:29）；agent 运行时 `push_reasoning_delta` hook（src/core/agent/runtime/assistant_stream.zig:262）只进 token 进度与 debug_trace
- UI 无消费：core/app 全目录无 reasoning_delta 渲染路径；src/core/session_manager/log.zig 无 reasoning 持久化（grep 零命中）；Ctrl+O 全文屏同样没有来源
- 现有「thinking」只是状态行：src/ui/assistant/pacer.zig

结论：展示功能是「接最后一棒」，链路前半段（解析、事件）不用重做。

## 讨论轮要回答的问题

1. 展示形态：流式 inline 展开 / 可折叠块（参照 Claude Code thinking 折叠）/ 只进 Ctrl+O 全文屏？折叠态的交互键位（与现有 transcript 键位冲突面）
2. 持久化：reasoning 进 session log（log.jsonl）还是仅当回合内存展示？reasoning 体积可达正文数倍，blob 化（D48）还是丢弃？resume/replay 后还能不能看到
3. 设置键形态：`show_thinking` 布尔？默认关（opt-in，与 ISSUE-51 prompt_suggestions 同纪律）？profile 层还是 repo-safe
4. 多步 tool loop 的 signature 回传：anthropic 系 reasoning_details 带签名，展示功能不得破坏现有 provider_state_json 往返（先核 orchestrator.zig:1874 project(arena, replay, calls, text, reasoning) 的用途）
5. 输出契约：fx ask --json / print 模式是否输出 reasoning 字段（output_contracts 影响面）
6. 隔离面：reasoning 是否进 compaction 材料与权限审查上下文（建议不进，纯展示面；orchestrator 注入规则已有先例）

## 验收口径（若实现）

- 开启后流式回合在 transcript 渲染 reasoning（折叠/展开形态按拍板），resize 矩阵零回归（按 AGENTS.md 先在 resize_tests.zig 落红测）
- 会话 resume 后行为符合拍板口径（持久化了就能再看，没持久化就不承诺）
- fx ask --json 的字段变化同步 output_contracts 与文档
- 多步 tool loop 的 reasoning 往返不回退（orchestrator 相关测试全绿）

## 风险

- transcript 渲染是最高风险面：reasoning × 折叠 × 滚动 × resize，红测先行
- reasoning 体积放大会话存储；持久化方案不定会锁死后续选择
- 部分 provider 的 reasoning 不含可展示文本（只有签名），展示形态要容忍空
- 与 Ctrl+O 全文屏的重复渲染路径要想清楚单一事实源

## 记录（2026-12-09）

- 仅记录未实现。排查 ISSUE-54 时顺带确认链路现状：解析与事件层已有，缺 UI 渲染 + 持久化 + 设置键三截

## 复核（2026-12-11，conductor）

锚点全部核实，且比原记录更「半成品」：

- `push_reasoning_delta` hook（deps.zig:266）全仓库无任何赋值方——只有声明和 assistant_stream.zig:262 的调用点，UI/app 侧零接线。展示功能要自己接这个 hook，不是「已有事件等消费」而是「预留了插口没人插」
- reasoning 文本在协议层确实完整解析（chat_completions_protocol.zig:733/1042），token 进度已消费 reasoning 字节数（assistant_stream.zig:258 consumeReasoning），所以「转圈时的 thinking 计数」是真的，缺的只是文本展示
- UI/transcript 目录 grep reasoning 零命中；session log 无持久化——与原文一致

量级判断（供讨论轮参考，未实现）：最小版 = hook 接线 + transcript 一种展示形态 + 设置键，估 150-300 行；持久化/resume/折叠交互是第二档，先不做。deepseek-reasoner 真实场景成立（用户当前模型池含 reasoning 模型）。


## 讨论轮裁决（2026-12-11，T-55）

双方 proposal 逐锚点亲核 + 数据独立复算后裁决：**暂缓实现，不归档**。全文见 .agents/tasks/T-55-ruling.md。

### 原文勘误（本轮实证）
- 「deepseek-reasoner 场景成立」不成立：用户数据里 deepseek 只有 deepseek-flash 且 reasoning_content 15/15 全 null；真实 reasoning 来源是 kimi/minimax/glm（11 月历史用法）。当前 prefs qwen4-max 零产出，最近 20 session 命中率 1/20=5%
- 「session log 无 reasoning 持久化」需限定：schema 层为真，但 reasoning 文本早已藏在 provider_replay.parts_json 落盘（4.0MB/2307 条，正文 16 倍），compaction 已在计数它。「第二档持久化」的存储成本已付过
- orchestrator.zig:1874 锚点是测试探针；生产调用 projectReplay :648/:3179/:4364/:4386/:9212/:9302/:9845
- 转圈 thinking 文案在 footer/paint_plan.zig:1819（footer 活区），非 pacer.zig

### 就绪方案（实现轮底稿）
正方 fx-pi1 最小版：流式 inline dim 块，复用 question_resolution 同源 replaceable 机制（store.zig:3155/:3167），新 RawEntryClass.reasoning 映射现有 block kind，零新键位零 painter 改动；show_thinking profile 布尔默认关照 collapse_tool_calls 全调用面；不持久化（resume 不显示写进文档）；隔离面天然不进（compaction/review/--json 逐一源码核实）。产品 ~180±50 行 + 测试 ~165 ≈ 345 总行。接线图/设置面清单/红测清单在 .agents/tasks/T-55-discuss-a/proposal.md。
反方硬约束三条并入：delta 借用切片必须 dupe（protocol:768）；.thinking 相位尾部几何 resize 红测（reasoning 先于 attempt_start）；密文/签名绝不渲染。真机验收须用 kimi/minimax/glm 之一。

### 重开条件（任一）
1. 最近 20 session reasoning 命中率 ≥30%（换回 kimi/minimax/glm 系）
2. 用户明确要「现在实时看 thinking」（需求本体优先于频率）
3. 不看 thinking 无法判断模型跑偏的具体事故

可选立即项（待拍板）：A 档 debug_trace 2 行（onStreamReasoningChunk 内 logf preview），零风险攒使用数据。

## 复测与 A 档落地（2026-12-20）

**重开条件①已触发**：合并会话分析 round 复测最近 20 session reasoning 命中率，session 级 6/20 = 30%（≥30% 重开线），assistant 条数级 650/664 = 97%。qwen4-max thinking 开启后（12-17~12-20）reasoning 大量产出，远超 12-12 记录的 5%。口径：扫 assistant 事件 provider_replay.parts_json 的 reasoning_content 非空。脚本 ~/.fx/scripts/session_analysis_round.py。

**A 档 debug_trace 埋点已落地**（commit 1f300a197e）：onStreamReasoningChunk 内 logf reasoning chunk preview（bounded 80 字节），零 UI 风险。TDD 红→绿（单测 26pass 全新缓存强制重跑），assistant_stream 相关 338 测试全绿 0 fail，reasoning e2e 5pass 无回归，真机 fake-gateway + FX_TRACE_LOG 坐实 trace 含 reasoning chunk preview。fmt/boundary/surface 全 EXIT=0。

**最小版实现待用户拍板**：~345 行方案就绪（正方 proposal 接线图/红测清单），重开条件①达标可开工。真机验收模型须用产 reasoning 的模型（当前 qwen4-max efforts 被 magpie 周期性 strip，见 ISSUE-56/upstream #9896）。

## 落地记录（2026-12-20，closed）

最小版实现合入 main 201640e187（cherry-pick fx-pi1 fe9fa3b6d），推双远端。流式 inline dim 块 + show_thinking profile 布尔（默认关）+ 零持久化零新键位。

**三签齐**：①conductor 亲跑窄跑 acceptance EXIT=0（全新缓存）②worker e2e 5/5 + 全量 10499/10507 零新增失败（唯一 history_snapshot base e275d330c9 同样崩溃，预存 load-flaky 正交）③fx-pi2 独立评审 pass sha=fe9fa3b6d（mutation 反证测试有牙、两独立 worktree 全量亲跑、真机 dim 样式复核 marker_count=1）。

**真机 conductor 亲驱**：main binary build EXIT=0，e2e tui-thinking-display 5 pass 0 fail EXIT=0（off 零渲染/on 单 dim 块/Ctrl+O 可见/resume 不显示/signature-only 零渲染），config get show_thinking 默认 false。

**裁决三硬约束全过**：delta dupe 单 entry 生长（mutation if(false)→resize 红测立即 FAILED）；.thinking 相位 resize 几何（width matrix + tiny heights + 帽 trim 回退）；密文/签名绝不渲染（reasoning_details 只进 replay envelope 不进 delta 流，第 5 e2e 断言）。

**非阻断观察**（评审 N1-N3）：hasLegacyWorkspacePreferences 不列新键属正常；reasoning_display App 级单缓冲 happy path 无并发（subagent 不赋值 hook）；O(n) dim 包裹受 256KiB 帽约束。第二档（持久化/折叠/pretty-print/flag/perf 升级）仍列不做。

