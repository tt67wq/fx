# ISSUE-47: 每回合给模型一行上下文状态（FreeHand 借鉴候选 1）

状态: open（方案已裁决，待用户拍板实现轮）
优先级: P2
来源: T-46 讨论轮正方提案 + conductor 裁决（.agents/tasks/T-46-ruling.md 第二节）

## 问题

fx 模型看不到自己的上下文占用：压力 nudge 只走用户侧 UI（orchestrator.zig:6376 push_interactive_notice），模型收不到任何占用信号，只能等自动压缩或溢出报错。FreeHand 每回合追加 turn/context tokens/cost/elapsed 一行给模型（runtime/agent.py:1590-1596），模型因此主动收敛行为。

## 方案（已核实锚点）

1. 回合开始向 within_turn_suffix 注入 role=.system、context_note=true、context_note_saved_text="" 的状态行（orchestrator.zig:5712 之后）
2. D95 机制存空串 → 旧回合状态行投影时消失；session.zig:2449-2452 补跳过空文本 note（+2 行）→「每回合替换」免费得到
3. 数据源 agent.request_token_calibration.cost.exact_input_tokens（与 footer 同源）+ request_capabilities 的 context_window
4. 守卫：calibration null/换模型被清（agent.zig:96-98）跳过
5. 阈值门控：≥ compact_at_tokens 25% 才注入，短会话零成本；不新增配置开关
6. 不碰冻结 runtime_context（D94 前缀缓存）

量级：产品 ~40-70 行 3 文件 + 测试 ~80-120 行。

## 验收口径

- 红测六条（T-46-ruling 第二节）：双回合恰一条最新 note、阈值上下、持久化空文本、投影跳过、压缩后不复活、换模型守卫
- advisory 非 corrective：埋点统计注入回合模型是否真缩短输出/减少大读取；无收益数据则按 MEMORY 教训否决归档
- 真机 ./zig-out/bin/fx 驱动长会话验证状态行出现且仅一条

## 风险

每条 ~30 token；阈值以下零注入已缓解短会话负收益。真实收益需数据证明，否则归档。
