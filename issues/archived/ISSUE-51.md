# ISSUE-51: 回合结束后 ghost text 建议下一条 prompt（SuPi prompt-suggestions 借鉴）

状态: closed（T-51 三轮实现+评审合入 main）
优先级: P2（opt-in，默认关）
来源: SuPi supi-prompt-suggestions 包调研（/tmp/supi-read，commit 8cd931c）+ 用户拍板

## 问题

回合结束后用户常要回一句短指令（「方案1」「commit」「你自己跑」），每次手打。SuPi 在空编辑器里显示暗色 ghost text 建议，→/Tab 一键插入不发送。fx 无此能力。

## 已拍板口径（用户 2026-12-09）

1. 独立配置键 `prompt_suggestions.model`（provider/model-id，默认 disabled），不复用 title 模型选择；profile 层 settings.json，不进项目 .fx.json（非 repo-safe 键）
2. Tab 可作接受键，但必须排在现有 Tab 语义链之后（app_input_runtime.zig:1338 起：help/settings 菜单循环 → auth picker → session scope → model/skills 菜单 → 裸命令 picker → @文件补全 → provider/model 补全 → inline completion），全部不命中且 suggestion 可见时才接受；→ 同样接受。冲突时现有语义优先
3. 隐私最小面照抄 SuPi：只发固定指令 + 末条 assistant 消息尾 ≤8000 字符；不发工具结果、文件内容、会话元数据

## 方案骨架（锚点已核）

1. 复用 src/core/session/session_title_generation.zig 模式（645 行先例）：回合外小模型请求、纯函数 Gate、15-20s 超时、输出上限（建议 ≤64 token）、防注入 instructions（末条消息是不可信素材）。新建 sibling 模块或泛化共用，实现轮定
2. 触发：turn_finished 正常结束（非 error/cancel）+ 编辑器空 + 交互 TUI；print/JSON/RPC 模式不出
3. ghost text 渲染进 src/ui/input/runtime.zig edit_state 旁挂 suggestion 态：dim 渲染、→/Tab 插入不发送、Esc 清除、任何输入隐藏、清空编辑器再现；新回合开始/dismiss 后失效
4. 失败静默降级（同模型同会话只警告一次），20s 超时放弃
5. 验收埋点：建议生成数/接受数（debug_trace），攒样本核接受率，无收益按 MEMORY 教训归档

量级估：产品 300-500 行（title 骨架复用后），大头在输入态机叠加（suggestion × paste placeholder × @补全 × 多行）与 resize 回归；e2e 须配 corpus 分类 + shard 权重。

## 风险

- 输入态机是最高风险面：按 AGENTS.md 先在 resize_tests.zig 落红测再修
- 每回合一次小请求计费：默认 disabled 零默认成本；选便宜模型可控
- Tab 链尾插入不得改变任何现有 Tab 行为（存量测试钉死）

## 落地记录（2026-12-09，T-51）

- 实现：0af0d7677（请求核+配置+输入态+接线+渲染，11 文件 +543）→ 81ca00e67（B1 竞态修复，3 文件 +98）→ config set/unset 支持（cli_config Writable + settings_store patch，conductor 补）
- 评审：fx-pi2 两轮。第一轮 changes-requested 抓 B1：poll 用 stream.active 判新回合，但 stream 复位滞后于任务创建（主循环 poll 先于 tick），约 1/5 回合建议被静默取消且无痕。修法：turn_started_ms > task.started_at_ms 区分真新回合；cancelled/unavailable 全 reason 补 trace。第二轮 approve：独立还原恰红 2 条 B1 测试，真机 6 回合 6 成 0 丢失
- 触发点偏差（已仲裁）：appendFinishedPrompt 而非 turn_finished——后者早于 history 落账，lastAssistantReply 会拿上一回合
- Esc 红测补 flushPendingEscape（已仲裁）：单发 0x1b 在 decoder pending，真实主循环 30ms 后 flush 才投递

## 使用口径（N1 转文档）

- `fx config set prompt_suggestions.model <裸模型 ID>`（同 FX_MODEL 口径，当前 provider 的模型 ID，不带连接前缀；带前缀会 provider_error 静默降级）；unset 关闭；也可手编 ~/.fx/settings.json
- 选非 reasoning 便宜模型：64 token 输出上限内 reasoning 模型只出思考不出 content（finish_reason=length），建议不显示
- 失败全程静默 + trace（event=prompt_suggestion generated/accepted/dismissed/unavailable），无用户侧警告（拍板口径未要求）

## 验收埋点义务（重开/归档条件）

攒样本核接受率（accepted/generated）。无收益按 MEMORY 教训归档。注意 unavailable 事件 run() 与 threadMain 各打一条，统计失败数去重。

## 教训（进 MEMORY）

- 本 checkout -Dtest-filter 窄跑命中缓存实际跑 0 测试（种 expect(false) 也不红）——红绿证据一律全量 zig build test；conductor 早期窄跑绿同样存疑，评审全量复证兜底
- stream.active 不是「回合进行中」的可靠判据：复位滞后于 UI 事件，跨 tick 比较须用 turn_started_ms 时间戳
