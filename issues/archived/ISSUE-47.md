# ISSUE-47: 每回合给模型一行上下文状态（FreeHand 借鉴候选 1）

状态: closed（2026-12-08 T-47 实现合入 main，三签齐；收益埋点复查义务保留，见实现记录）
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

## 实现记录（2026-12-08，T-47 TDD 轮）

- 改动 +58/-0 两文件：orchestrator.zig 回合开始注入（calibration 同源、model 守卫、compact_at/4 阈值、D95 空 saved_text）+ session.zig 投影跳过空 note；千分位函数带单测
- 三签：conductor 窄跑 exit 0 + fx-pi2 独立评审 approve（review.md commit 678f4da5d）+ 真机 tmux 三回合 notes 0/1/1（fake gateway usage=200000，请求体 /tmp/t47_tui/bodies.jsonl conductor 复核）
- 全量 zig build test：fx-pi2 亲跑 exit 0（约 12 分钟），conductor 合入前复跑 exit 0。此前 conductor 4 次"挂起"实为误判：zig build test 成功时静默无输出，0% CPU 的 /bin/sh 是 MCP 孤儿清理 helper 设计性空闲（src/mcp/io/process.zig:71），非卡死
- 已知边界：resume 新进程清校准（agent.zig:143），resume 后首回合无状态行，属守卫设计内
- 收益埋点义务保留：后续会话分析核注入回合模型是否收敛，无收益数据按教训归档重开评估
