# ISSUE-58: steering 重写回合被记成 failed，污染失败率统计

状态: open（小修，可直接做）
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
