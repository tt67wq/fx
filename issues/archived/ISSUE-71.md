# ISSUE-71: 后台 shell 会话 watch 投递（monitor 最小替代）

状态: closed（已实现并合入 main，三签齐 + Finding A 修复 + 真机验证通过）
优先级: P2（conductor 等 worker / 盯 pipeline 主场景免轮询；完整 monitor 排队）
来源: 2026-12-18 官方 fx 更新盘点 → monitor 讲解 → 最小替代展开讨论；上游 v0.0.19 experimental.monitor（upstream/main @ 1efd2117）
关联: ISSUE-65（探查型循环护栏，watch 是外部事件不冲突）；D60（链式 waiter 纪律，互补：waiter 管 agent 主动等，watch 管命令主动报）

## 问题

agent 等 CI / worker / 部署只能反复跑 shell 查询：每次占一个 turn、烧一次模型调用，还容易掉进等待型循环。上游 monitor 工具（core/monitor 八文件 ~9500 行）解决此事，但依赖 managed_execution 之外还有 child_env、regex、schedule、saved、menu 等本仓没有或形态不同的模块，整套搬运成本高。

## 方案：不建新模块，给现有后台会话加窄通道

给 shell 工具加可选 watch 布尔参数（仅 yield_time_ms=0 启动的 captured 会话可用）。主循环每秒扫被 watch 的会话：攒够新完整行或命令退出时，打包成一条消息经 App.postAgentMessage 投进 agent 收件箱——空闲 agent 开新 turn，忙 agent 在下一 steering 边界合并。安静时只读一个计数器，零模型调用。

骨架全部现成（证据锚点，本地 @ f5d3866b9）：

| 能力 | 现成对应物 | 锚点 |
|---|---|---|
| 后台命令生命周期 | managed_execution，captured 上限 64 | src/core/execution/managed_execution.zig |
| 立即返回启动 | shell yield_time_ms=0 → return_when=.started | src/tools/shell/shell.zig:888 |
| 输出增量回调 | CommandOutputCallback / on_output_chunk | src/core/execution/command_runner.zig:21 |
| 投递收件箱 | App.postAgentMessage → worker.postMail | src/main.zig:2140 |
| 空闲唤醒开 turn | 子代理 report 同一条邮路 | app_agents_runtime.zig deliverReport |
| 忙时边界合并 | takeSteeringBoundary | src/core/agent/worker_runtime.zig:1407 |
| 不可信帧头 | agent_frame.message_header 口径 | src/core/shared/agent_frame.zig:20 |
| 命令权限审批 | shell 同一套 command_admission，watch 不豁免 | 复用零新增 |

上游 app_monitor_runtime.zig 自述本质："posts each event directly to that instance's worker queue like a subagent message"——同一条邮路本仓已有。

改动面预估 ~400-500 行：
- shell watch 参数（schema + decode + 透传）~50 行
- 纯逻辑 event 打包器（照抄上游 event.zig due() 语义：≥10s 间隔、≤20 行、≤2KB、退出立即发不受节流）~100 行含测试
- 主循环每秒扫描接线（对照上游 app_monitor_runtime 只留流式一路）~150-250 行
- 帧头文案 + 会话日志事件 ~50 行

## 与完整 monitor 的丢失对照表

| 丢掉的 | 完整 monitor 怎么做 | 最小版后果 | 疼不疼 |
|---|---|---|---|
| 定时执行 every+command | 30s~30d 调度器，输出/退出码变化才唤醒，单次 60s 超时 | 只能盯长驻命令；周期检查仍靠 agent 自己 sleep 或 cron | 中：盯 PR 状态类场景覆盖不到 |
| 定时提醒 every+prompt | 无命令的纯提醒调度 | 没有「每小时提醒我」能力 | 低：非核心诉求 |
| until 正则自动结束 | 整行正则命中即停 | 命令要自己退出（gh run watch 会）；tail -f 类需 agent 手动 stop | 中：可用 grep -m1 变通 |
| 崩溃/重开恢复 + 审批保护 | saved.zig 存审批摘要，重开只重启有审批的 monitor（上游 finding /284） | resume 后 watch 丢失，agent 需重新起 | 中：刻意不做恢复来绕开此坑 |
| /monitor 菜单与 UI | menu.zig 940 行列表/停止交互 | 只有 shell interact/stop 兜底，无专门视图 | 低 |
| mon-N 稳定 ID 与 output_log | 独立 ID 空间 + mon-N.log 落盘 | 沿用 shell-N 会话 ID，输出走现有 replay store | 低：换名字而已 |
| 100 条事件自杀上限 | 到顶自动结束防失控 | 必留护栏，不算丢 | 必留 |
| 2 秒观察期防打脸 | 立即失败的命令不建 monitor 直接回结果 | 必留，否则「刚说开始盯就失败」体验差 | 必留 |
| 实验门控编译剔除 | experiment_build 门控，稳定版零二进制成本 | 建议 opt-in 设置默认关，不做编译剔除 | 低：几百行体积可接受 |

总结：丢掉调度器、恢复、专用 UI 三块；保住流式监听、唤醒、防刷屏主干。conductor 等 worker、盯 pipeline 主场景恰好只用主干。日后 every/until 需求被证实高频，再按上游 schedule.zig / line_match.zig 分块补，event 打包器可直接复用。

## 安全红线（不得省）

1. 投递文本必须带不可信帧头（照 agent_frame.message_header 口径）：命令输出永远不是用户指令，权限模型红线，上游同款。
2. watch 不改权限：命令启动过正常审批；不存在「watch 的命令免审」。
3. 不做 resume 恢复是刻意取舍：宁可丢 watch 也不引入「无审批记录自动重启命令」的攻击面（正是上游 finding /284 修过的坑）。重开后 agent 发现 watch 没了再起一次，审批重新走。
4. 事件文本 terminal-safe 转义；100 条上限与 2 秒观察期必留。

## 验收

- 红测先行：fake 命令打印 → idle agent 收到消息开新 turn；忙 agent 断言边界合并；刷屏命令断言 10s 节流；命令退出立即投递不受节流限制。
- resume 后 watch 明确消失且有告知 agent 的提示文案。
- 投递消息带不可信帧头；watch 命令照常过权限审批（回归）。
- 窄跑 shell / managed_execution / worker_runtime 相关测试绿 + zig build 后真机 tail -f 驱动一次端到端。

## 备注

- 上游 D 编号 / finding 引用落地时改写为本仓 issue 引用。
- opt-in 设置键形态走 fx-cli-shape skill 审一遍（候选 experimental.watch 或 shell watch 参数自带开关，倾向后者：参数即开关，不加全局设置）。
- 与 ISSUE-67/68/69 无依赖，可并行。


## 落地记录（2026-12-19）

- 红测 commit 11bae7fdb：watch_event due/compose 缺席编译红，全量 EXIT=1（conductor 亲核 /tmp/t71_red.log）。
- 实现 commit f12154399（fx-pi1 impl）：+1202/-11，8 文件。watch_event 纯打包器（due/compose/frame）、managed_execution Entry watch state（additive，bounded buffer + watchCaptured/takeWatchEvents）、shell watch 参数（仅 captured yield_time_ms=0）、app_agents_runtime tickWatches 每秒 pollDue、orchestrator resume watch_loss_note、agent_frame watch_header、builtins/tools watch spec + hash pin。
- Finding A 修复 commit 0b0d1d54b（conductor）：managed_execution.zig:1229 final-event 路径 cross-allocator free，deinit(alloc) 改 deinit(self.alloc) 与填充 allocator 一致。评审记 latent non-blocking，合入前顺手修掉不留坑。
- 三签：impl 全量 10173 pass/2 skip/1 fail（history_snapshot 预存 flake，68 clean-base 坐实）；conductor 独立全量复跑一致 + ownership 核（builtins/tools.zig 追认）+ 真机亲跑 PASS；fx-pi2 review pass sha=f12154399 exit=1，9 项全过，安全红线四核（不可信帧头/不免审/不做 resume 恢复/terminal-safe+100上限+2秒观察期+bounded buffer），vacuity 双探针还原，blocking none。
- 真机验证（main 二进制 0b0d1d54b）：tail -f watch→framed output→idle agent new turn→exit final event，untrusted header 在 transcript，session log 2 frames，exit 0 clean stderr，ALL PASS。
- 评审非阻塞 finding B（trace 计数含 watch-loss note，debug only）/C（postAgentMessage 失败通知丢弃但输出仍可经 session delivery/replay 取回）记录不修。
- fx-cli-shape 裁决：watch 是 shell run action tool 参数（与 yield_time_ms 同层），extend-before-adding，不加全局设置。CLI surface 不变。
