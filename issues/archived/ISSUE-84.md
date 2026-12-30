# ISSUE-84: codemode 内联卡片 —— compact transcript 按参考截图渲染脚本 / 嵌套调用 / 输出 / 耗时

状态: closed（c46153b3e0 落地，含分组修正与 Ctrl+O 专用详情移除）
优先级: P2（纯展示，不改行为）
来源: 2026-12-30 用户给参考截图（blood-code 的 codemode 卡片样式）要求照改
关联: ISSUE-79（Ctrl+O 全屏详情，本次不动）

## 问题

compact transcript 里 codemode 调用走通用工具组渲染：只有一行

```
● 1 tool call · 1 read
└ Ran script <活动短语>
```

脚本、嵌套调用、输出都要 Ctrl+O 才看得到。

## 方案（已落地）

- 新增 `src/ui/transcript/codemode_card.zig`：`render(alloc, *const ToolDetailRecord, Options) !?[]u8`。
  - 标题行 `╭─ codemode ────…`，总宽取 `min(cols, 80)`。
  - 脚本预览：前 4 行，超出写 `... (N more lines)`。
  - 嵌套调用逐行：`✓ / ✗ + 名字 + 参数预览 + 耗时`，超宽时只裁参数、保留耗时；`nested_call_overflow` 写 `... additional calls not recorded`。
  - 输出预览：`tool_result_display.contentForDisplay` 去包装、`displayBody` 去掉模型可见的 `Nested tool calls…` 头，前 4 行。
  - 页脚 `╰──── Took Nms ──`；仅 live 且时间戳齐全时写 `Took`（resume 不伪造），未结束写 `Running…`，失败/取消/拒绝附后缀。
  - tab 折 4 空格，控制字符经 `IncrementalTerminalSafeEncoder` 转义；行裁剪 `display_width.prefixByWidthIgnoringAnsi`。
  - `cols < 24` 或无 `script` 参数时返回 null，调用方回退旧渲染。
- 挂钩：`src/ui/transcript/tool_group_projection.zig` `formatGroupBlock` —— 仅当 `!collapse_tool_calls and focused_entry_id == null and status_indices.len == 1` 且 detail 是 `codemode`、outcome 非 cancelled 时用卡片替换。折叠、聚焦、多条调用成组、cancelled 都保持旧渲染；Ctrl+O 全屏详情（expanded 路径）不受影响。
- 行级 provenance：首行 `group_header`，其余 `group_child`，保证增量重建能把整张卡片一起重算。

## 验收

- 单测（`codemode_card.zig` 6 条）：整卡逐字节、80 列上限与裁剪、`... (N more lines)`、耗时/结果/只读回放、控制字符与 tab、过窄/缺 script 回退。
- 单测（`tool_group_projection.zig`）：单条 codemode → 卡片；折叠/聚焦/两条成组 → 旧的一行摘要。
- E2E（`tests/e2e/codemode-display.test.ts`）：compact scrollback 断言 `╭─ codemode ─`、脚本行、`✓ read_file … Nms`、`✗ run_command … Nms`、输出、`╰─+ Took \d+ms ─`，且不再出现 `1 tool call`；颜色断言 ✓ 绿 ✗ 红。原 Ctrl+O / resume / 主题 4 条用例保持绿。

## 备注

- 无行为、无配置键、无 JSON 输出面变化；描述与工具 schema 未动。
- 全量 `zig build test` 仍受 ISSUE-83 里记录的预存编译错误阻塞（与本次无关）。
- 运行中（未完成）的 codemode 调用同样显示卡片，页脚为 `Running…`；因此 `tests/e2e/codemode-cancel.test.ts` 的就绪等待从 `Running script` 改为 `╭─ codemode` + `Running…`。
- 该文件第一条用例（prepared shell worker cancel）在改动前的基线上同样失败（隔离 HOME 只广告 codemode，`fakeShellRun` 发的 shell 调用落空），非本次引入；第二条 codemode sandbox cancel 改动前后都绿。

## 后续修正（2026-12-30，conductor）

用户实测发现「跑着跑着 UI 变回旧样式」：同一 step 的多条 codemode 调用共享 presentation_group_id，成组后走通用 N-tool-call 摘要，卡片只在单条时出现。修正：

- 组内全部是 codemode（非 cancelled、有 script 参数）且未折叠/未聚焦时，逐条渲染卡片，不再折叠成组摘要（tool_group_projection.zig groupRendersPerCallCards + 两条安装路径）。混合组、折叠、聚焦、cancelled 保持旧渲染。
- 按用户要求移除 ISSUE-79 的 Ctrl+O 专用详情（appendCodemodeDetailContent 及配套 helper/测试）：Ctrl+O 对 codemode 回归通用详情（script 参数行 + 完整 result body 含 nested summary 头）。内联卡片成为唯一 codemode 专属展示。
- 单测改钉新语义（组内两调用=两卡片、通用详情无 Script completed/Wall time）；resize 矩阵测试对齐（窄列 wrap 口径）。
- E2E：codemode-display 6/0（新增同 step 双调用双卡片用例，修前红：cards 0≠2）；codemode-cancel 2/0（第一条预存失败顺手修：fake gateway 广告 shell 但 codemode-only 默认 profile 不暴露，加 --profile main，沿 T-stale-unit 先例）。
- 窄单测 codemode+tool group+collapsed 271/271；fmt/public-surface 0；help exit 0 stderr 0。
