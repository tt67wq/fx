# ISSUE-67: auto-compact 触发点扣除固定开销（借鉴上游 due() 修正）

状态: open（演进点记录，方案就绪待实现）
优先级: P1（小改动高收益：修一个可复现的过度压缩缺陷）
来源: 2026-12-18 官方 fx 更新盘点（upstream/main @ 1efd2117，v0.0.20+）；上游提交 "Start automatic compaction when the conversation fills its share"（2026-12-15）
关联: c03d8a35f（auto-compact 状态行标注，本 fork 已做，正好配套）

## 问题

本地 `window.zig:129` 的 `due()` 用整个请求对比阈值：`request >= at`。指令 + 工具定义（fixed 部分）是压缩缩不掉的；当它们占满窗口大头时（MCP 工具多、AGENTS.md 长的会话），每轮请求都过线，等于每轮都触发压缩，白付一次总结调用还反复破 prompt cache。

## 上游做法（证据锚点）

- `git show upstream/main:src/core/compactor/window.zig` `due()`（约 :134）：

      const usable = self.usable_tokens orelse return request >= at;
      const fixed = self.fixed_tokens orelse return request >= at;
      if (fixed >= usable) return request >= at;
      return @as(u128, request -| fixed) * usable >= @as(u128, at) * (usable - fixed);

  语义：只用「对话可压缩部分」对比「扣掉 fixed 后可用空间的 percent 份额」。fixed/usable 未知时回退旧行为，向后兼容。
- 本地 `Size` 已有 `fixed_tokens`/`usable_tokens` 字段（window.zig:40 附近），只差 due() 这几行。
- 上游配套测试："automatic compaction starts when the conversation fills the set share of the room the fixed part leaves"（upstream window.zig:519）。

## 方案

最小移植：只改 `due()` + 搬对应测试（红测先行：构造 fixed 占大头的 Size，断言旧逻辑误触发）。保留本地绝对 tokens cap（settings.min_tokens 那套），上游删 cap 的动作不跟。

## 验收

- 红测：fixed 占窗口大头、对话很短时 `due()` 为 false；旧实现先红。
- 窄跑 compactor 相关测试绿；`zig build` 后真机开一个 MCP 工具多的长会话确认不再每轮压缩。
- 状态行 compact at 数值口径与新触发点一致（c03d8a35f 的显示逻辑核对一遍）。

## 备注

- 上游同文件还有 correction（估算校准）等改动，本地已有，不在本 issue 范围。
- 改动量预估 ~10 行 + 测试。
