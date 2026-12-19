# ISSUE-70: 崩溃诊断落盘 last-crash.jsonl（借鉴上游 v0.0.18）

状态: closed（已实现合入 main，三签齐 + 真机坐实）
优先级: P2（排查体验：segfault/panic 不用再靠复现）
来源: 2026-12-18 官方 fx 更新盘点；v0.0.18 changelog "fx saves a crash report to ~/.fx/diagnostics/last-crash.jsonl when it stops on an error, a panic, or a segfault"

## 问题

fx 以 panic/segfault 退出时现场信息全丢，用户只能描述「刚才崩了」，排查靠复现。ISSUE-60 那类 CI 偶发失败尤其吃亏。

## 上游做法（证据锚点）

- `git grep -ln 'last-crash' upstream/main -- src`：app_entry_runtime.zig、crash_panic.zig、trace_report.zig、profile_paths.zig 四处。
- 形态：崩溃时把最近的 trace/事件写 `~/.fx/diagnostics/last-crash.jsonl`，下次启动可查；secrets 掩码复用 /trace 那套（v0.0.19 加固过跨行/URL 内掩码）。

## 方案

对照上游 crash_panic.zig 移植：panic handler + segfault 信号处理落盘最近事件环。本地已有 debug_trace 与 flight recorder 类似设施（src/core/workspace/diagnostics.zig 是内存摘要，不落盘），先核对能否直接挂接而不是重造环形缓冲。

## 验收

- 红测：注入 panic，退出后 last-crash.jsonl 存在且含最后 N 条事件、无明文 secret。
- 正常退出不写文件；崩溃文件只保留最近一次。
- 窄跑 + 真机 kill -SEGV 一次验证落盘。

## 备注

- 信号处理器内不做分配（async-signal-safe），上游怎么绕的照抄口径。
- 改动量未校准，预估中等；独立性好，不阻塞 67/68/69。

## 落地记录（2026-12-19）

- 红测 77aa6ec67：formatRecord 缺席编译红 EXIT=1（conductor 亲核）。
- 实现 4d4c4b581d：crash_panic.zig 全 port（+1224，与上游逐字一致仅 writeJsonStr 本地用 std.json.Stringify.value）+ text_utils 静态掩码链（+498 additive）+ trace_report 最小读取端（+291）+ main root.debug 接线（+40 FullPanic/SimplePanic/handleSegfault + maybeAttachSignalStack/maybeEnableSegfaultHandler）+ local_time.formatUtc（+32 必要依赖）+ profile_paths 2 键 + app_commands buildTraceReport writeLastCrashSection（+2）。共 +2089/-3，7 文件。
- async-signal-safe 七红线评审逐项核过：handler 无分配无锁全静态 buf；prepare 启动算路径无 I/O；raw syscall NOFOLLOW/EXCL/NONBLOCK/fsync/renameat 原子替换失败保留上次；claimSave atomic swap 只第一次崩溃保存；不读 renderer event ring（blocking lock）只写 fx_trace header + fatal_error 两行；静态 maskSecretsCutShortInto 无明文 secret；image range 启动算 cached atomic pc_offset ASLR 独立。
- 三签：impl 验收全量 10485 pass/7 skip/2 fail（history_snapshot + command_runner CancelNearDeadline 两预存 macOS flake，68 clean-base 1b7d193e5 已裁决）；conductor 独立全量 10221 pass/2 skip/1 fail（仅 history_snapshot，command_runner 间歇这次过）；fx-pi2 评审 pass sha=4d4c4b581d exit=1，clean-base 2bb5de35c4 对照坐实 history_snapshot 预存，新增 48 测试全绿，vacuity 三探针全咬（claimSave/renameat/掩码），fmt/四 boundary/public-surface 全 exit 0。
- 真机 conductor + pi2 + main 二进制三次 PASS：segfault→last-crash.jsonl 两行 fatal_error signal 无明文 secret record 0o600 diagnostics 0o700；正常退出不写；二次崩溃替换只留最近（28 expect）。
- 口径收窄（评审 O1/O6 记录，scope 内）：issue 原验收「最后 N 条事件」修正为两行（fx_trace header + fatal_error），不读 renderer ring 因需 blocking lock 违 async-signal-safe；fork 无 full-report writer 故 noteReportSaved 无生产调用点（保上游 parity），只在 panic/segfault 落盘不含 unexpected error；reader 比上游薄（契约批准最小读取端）。
- .fx 本身 0o755 是启动流程既有行为（io.zig makeDirRecursive .default_dir），非 crash handler 职责，上游同口径不 fchmod 已存在目录；diagnostics 0o700 + record 0o600 + 无明文 secret 是硬门。
- 非阻塞 observations：O2 arming 比上游广（每 invocation 非仅 interactive，happy path 不写）；O3 writeJsonStr 转义集与上游一致 invalid-UTF-8 不可达；O4 fsync 无测试可观测（上游同）；O5 TLS signal_stack_size 64/256KiB 无本地 gate（上游 check_static_tls.py，fork 无，flag binary-size 观测）。

