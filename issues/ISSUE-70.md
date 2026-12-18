# ISSUE-70: 崩溃诊断落盘 last-crash.jsonl（借鉴上游 v0.0.18）

状态: open（演进点记录，待实现）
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
