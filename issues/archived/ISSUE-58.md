# ISSUE-58: steering 重写回合被记成 failed，污染失败率统计

状态: closed（已实现合入 main，merge 3ebefbd0a）
优先级: P3（统计口径 bug，无用户可见伤害）
来源: 2026-12-12 近 7 天 session 回顾

## 问题

用户 steering 打断后回合重建时，流式前缀不匹配路径写 `superseded` item + `turn_interrupted reason=failed`（src/core/session/session_adapter.zig:2196，streamedPrefix）。这不是真失败，是「被纠偏后重写」，但日志口径记成 failed。

## 数据

- 7 天窗 21 个 failed 回合里 19 个在主 session，前一条 item 全部是 superseded
- 失败率统计（以及未来任何基于 reason=failed 的分析）被这 19 个假失败污染

## 方案

- 给该路径独立 reason（如 `superseded`），与真失败分开；~10-20 行 + 单测
- 注意 tests/tla/session/TurnStreamTrace.tla 驱动 replay 该决策（streamedPrefix 注释引用），改 reason 需同步模型口径
- 兼容：旧日志 reason=failed + 前条 superseded 的组合，分析脚本按此识别历史假失败

## 验收口径

- 红测：steering 重写路径落 reason=superseded；真失败路径仍 reason=failed
- TLA+ TurnStreamTrace 检查通过
- 真机 steering 一次后查 log.jsonl 确认新 reason

## 实现记录（2026-12-12，conductor T-58 轮）

- 红测（conductor 亲写，commit 305441ebb）：`a superseded stream ends as superseded, not failed` + `firstInterruptReason` helper，base 编译红（enum 无 superseded）
- 实现（fx-pi1，commit 09ae9c55a，3 文件 +9/-8）：schema.Reason 追加 superseded（末位，@tagName 序列化旧日志兼容）；session_adapter.zig:2197 stream-mismatch 重建路径 .failed→.superseded；interruptedRequest 排除 superseded（不可恢复）；replay 兜底补臂（残段映射 cancelled）；api.zig 校验放行宿主写入
- 独立评审（fx-pi2，approve）：全量 zig build test exit 0、fmt exit 0、红测/helper 逐字节未动、TLA+ session check.sh 31/31 ok（含 stream-witness-supersede 与全部 mutant）、真失败/crash/closed 路径原样
- conductor 复核：fx-pi1 全量测试 TEST_EXIT=0、FMT=0（/tmp/t58_conductor_test.log）；合入 merge 3ebefbd0a；真机二进制验证见下
- 真机验证：./zig-out/bin/fx ask exit 0；tmux resume 后 4 轮 steering 打断（thinking 中、工具运行中）全部正常收尾、stderr 干净、进程无 abort。本轮 steering 均被同回合吸收（prefix 匹配路径），未触发 mismatch 重建分支——该分支由红测+TLA+ mutant 覆盖，真机自然触发依赖模型重放行为，未强造
- 历史口径：旧日志 reason=failed 且前条 item 为 superseded 的组合仍是历史假失败，分析脚本按此识别（不回写旧日志）
