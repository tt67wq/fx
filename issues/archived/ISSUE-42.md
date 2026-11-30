# ISSUE-42 — 等人/等权限的时间计入 codemode 脚本预算：交互完成后脚本仍被判超时，答案白给

- **状态**: closed（2026-11-30 归档，won't fix：用户判定不值得修。讨论轮裁决与分析保留在正文供将来参考；代码零改动）
- **发现时间**: 2026-11-26
- **来源**: 全量 169 个 session 日志分析（11-19 后超预算 1.5 倍以上的失败 12 次：ask_user_question 等待 7 次、权限等待 5 次）
- **关联模块**: src/tools/codemode/host.zig:271（deadline 固定墙钟）、src/tools/codemode/host.zig:693（interruptHandler）、src/tools/codemode/bridge.zig:59（applyAmbientBudget 注释声称 permission wait 不吃命令预算，但脚本 deadline 本身照走）

## 现象

deadline_ms 在 eval 开始时一次性定死（now + timeout_ms），之后任何阻塞等待都计入：

| 样本 | 预算 | 实际 | 阻塞点 |
|---|---|---|---|
| ask_user_question ok, 369118ms | 120000 | 369121 | 用户 6 分钟后回答，答案已返回，脚本仍判 Timeout |
| ask_user_question ok, 275864ms | 120000 | 275867 | 同上 |
| run_command denied, 60011ms | 30000 | 60012 | 权限 review_unavailable 等待 60 秒 |

后果链：嵌套调用**已成功完成**（用户答了 / 权限判了），但 drain 循环发现已过 deadline，整个脚本报 Timeout，text() 没跑、store 写入丢弃、模型只看到 "Last nested output before failure (ask_user_question, ok, ...)"。用户的回答实际上被扔掉，模型往往重新问一遍。

bridge.zig:59 的 applyAmbientBudget 已经把权限等待从**命令**预算里摘出来（采样在 admission 之前），说明"人等的时间不该算机器账"的原则已被接受，只是没贯彻到**脚本** deadline。

## 修法

方向（涉及 deadline 语义，需要评审）：

1. **A 等待暂停计时**：嵌套调用进入"等人"阶段（ask_user_question、权限 prompt/review）时记录起点，返回后把等待时长加回 deadline_ms 与 ambient_started_ms。QuickJS interrupt handler 读的是同一字段，无需改中断逻辑。
2. **B 完成后宽限**：drain 发现超时时，若最后一个嵌套调用刚成功返回（如 <1s），允许脚本继续跑到下一个检查点。实现小但语义含糊，治标。

倾向 A。需要同步考虑：grace_deadline_ms（ISSUE-33 引入）与本改动的叠加顺序；取消（Esc）路径不受影响。

## 处置

- [ ] 方案评审（A/B，倾向 A）
- [ ] 落地 + 单测：模拟慢 ask_user_question 后脚本仍能 text() 收尾（红→绿）
- [ ] tests/tla 若有 recovery 相关模型需核对是否覆盖此语义
- [ ] 观察指标：下轮 session 分析 "overshoot: user-wait/permission-wait" 是否归零

## 性价比排名（2026-11-26）

第 6 / 6。12 次 / 约 8 个 session，频率最低但单次伤害最重（用户答案被扔）。deadline 语义评审 + TLA 核对成本高，单独排期，不建议砍掉。

## 讨论轮裁决（2026-11-30，T-42-discuss-a/b + conductor 仲裁）

双 worker 论证 + conductor 实核，仲裁书 .agents/tasks/T-42-ruling.md（本地不入库）。结论：拒 full A（记账/cap/文案对实测过度设计）、拒 naive B（host 返回边界分不清人等迟到与机器预算耗尽迟到，宽限一切会撞坏 host.zig:1947 单测 + 4 个预算耗尽 e2e）。采合成最小方案：

1. bridge 每次嵌套 call 给 check.observer 包计数 wrapper，复用既有等人打点（permission_prompter.zig:34 approval / ask_user_question.zig:124 question，WaitKind 四值），记「本次是否进过等人 wait」bool，经 argument_error 同款回调交 host。worker_runtime 零改动。
2. host 迟到返回处（host.zig:1366/1369）：bool 真 → 武装既有 grace（now+500ms）收尾、不置 timed_out；bool 假 → 现状 Timeout。drain/interruptHandler/入口检查不改。
3. 口径纠正：review_unavailable 60s 是 auto review 模型传输超时（beginModelWithSchemas，无 wait_start），属机器等待，本修不覆盖那 5 个样本。验收口径改为「user-wait overshoot 归零；review-transport 另计」。
4. cap/时长记账/waited_ms/README/description/TLA 均不动。理论场景「答案后再跑嵌套调用」不支持（12 样本无此需求，入口 1294 挡住）。

测试门 7 项见仲裁书；实现轮 TDD 红先行，机器不变量（LateSuccess 仍 Timeout + 4 e2e）是硬门。

## review-transport 补充分析（2026-11-30，T-42-rv-analysis）

全量 184 session 复扫（脚本与报告 .agents/tasks/T-42-rv-analysis.md，本地）：真实 review_unavailable 事件 8 次 / 5 session，7 次脚本 Timeout 但 partial 全保留、模型全部正确改道自愈，无答案丢失。5/8 集中在 11-22 02:03-02:20 一个故障窗口，其后 8 天零新增。等待恒 ≈60s（review 30s deadline × 2 次尝试，auto_classifier.zig:389），是确定性上界。裁决：不并入本修、不另立 issue；观察哨重开条件 = 单周 ≥5 次或出现 partial 丢失/模型误判样本。合成方案照旧进实现轮。

## 暂缓与任务拆分（2026-11-30，用户决定）

实现轮当天启动后中止：conductor 预读测试装置耗时过长（上千次只读调用），没有写出任何测试，也没有派发 worker。用户判定继续推进的成本不值，先暂缓。方案裁决与两份分析仍然有效，代码零改动。

重启时不再按「一次写齐 7 项测试门」推进，拆成三个可独立验收的小任务，按序做，做完一个再派下一个：

| 任务 | 内容 | 验收 |
|---|---|---|
| T-42-a 红测先行 | 只写仲裁书测试门 1：host.zig 仿 grace 系列加等人迟到主案 + 无 wait 对偶；bridge.zig 用 TestCodemodeRuntime + grep ask 规则 + 睡眠 stub prompter 造真实等人等待 | `zig build test` 恰好这两案红，其余全绿 |
| T-42-b 最小实现 | observer wrapper 记等人 bool 经回调交 host，迟到处武装既有 grace、不置 timed_out；机器预算路径逐字不动 | T-42-a 转绿 + 测试门 2/3/4/5/7 全绿 |
| T-42-c 口径钉死 | 补测试门 6（review 模型请求过预算仍 Timeout）+ ISSUE-42 验收口径核对 + 二进制真机验证 | 门 6 绿 + ./zig-out/bin/fx 实机交互确认 + CI 精确 commit 全绿 |

优先级降级：从「单独排期尽快做」降为「队列尾部，等 ISSUE-44 之后再议」。伤害面不变（12 样本 / 约 8 session，用户答案被扔），但频率最低，且 review-transport 分析证明多数超时场景模型能自愈。

重启条件（满足其一）：

- 用户点名要做。
- 下轮 session 分析发现 user-wait overshoot 新增样本（基线 7 次 ask + 5 次权限里的真·人工 deny 部分）。

本轮产物保留：仲裁书 .agents/tasks/T-42-ruling.md、分析 .agents/tasks/T-42-rv-analysis.md（本地不入库）。worker fx-pi1/fx-pi2 与 worktree 已回收，重启时按 conductor 流程重建。

## 归档决定（2026-11-30，用户拍板）

用户判定此问题没必要修，直接归档。频率最低（12 样本 / 约 8 session），review-transport 分析显示多数超时场景模型能自愈，修复成本（deadline 语义 + 7 项测试门 + 真机验证）超过收益。上文「暂缓与任务拆分」节保留作历史参考，不再排期。若将来 user-wait 丢答案样本显著增多，可参照仲裁书重开。
