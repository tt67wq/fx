# ISSUE-83: codemode 描述教模型 `tools.read_file(...)`，但 Lua 沙箱里没有这个函数

状态: closed（057da99c74 落地）
优先级: P2（模型照描述写脚本会 Lua 报错 nil value，浪费一整轮）
来源: 2026-12-30 用户问「codemode 是否支持批量 tool 执行」，核源码时发现
关联: ISSUE-73（同属描述教错脚本写法的先例）

## 问题

`codemode_description` 的开头写着：

```
Call sync tools: local r = tools.call("run_command", {command = "..."}) or tools.read_file({path = "..."}).
```

但 `lua_host.zig` 往全局 `tools` 表里只注册了 `call` 和 `list` 两个字段（lua_host.zig:581-587）：

```c
c.lua_newtable(l);
c.lua_pushcclosure(l, toolsCallCallback, 0);
c.lua_setfield(l, -2, "call");
c.lua_pushcclosure(l, toolsListCallback, 0);
c.lua_setfield(l, -2, "list");
c.lua_setglobal(l, "tools");
```

没有 metatable、没有 prelude、没有 per-tool 闭包注入（bridge.zig 不碰 Lua 栈）。所以脚本里 `tools.read_file({path = "x"})` 会得到 `attempt to call a nil value (field 'read_file')`。

同一段描述后面还自相矛盾：`searchTools/describeTool/text/store/load are globals, not tools.X`——唯独开头教了一个 `tools.X`。

## 证据锚点

- 描述正文：`src/builtins/tools.zig:682`（`or tools.read_file({path = \"...\"})`），也在 `codemode` 的 `model_schema.description` 里（tools.zig:689 复用同一常量）。
- 沙箱面：`src/tools/codemode/lua_host.zig:580-587` 只注册 `tools.call` / `tools.list`。
- 白名单里 `read_file` 是合法名字（`src/tools/codemode/bindings.zig:26`），但只能经 `tools.call("read_file", {...})` 调用。
- 全仓 `tools.read_file` 只出现在描述里；tests/e2e 与 lua_host_tests 里没有任何用例教这种写法（lua_host_tests.zig:88-101 的 ISSUE-73 用例反而钉住「face 是 bare tools.call」）。
- 描述未被 byte-exact 哈希钉住：`tools.zig:806` 的哈希测试只遍历 `all`，codemode 只在 `gated_all`（tools.zig:766）；全仓搜 `Lua 5.4 sandbox for multi-step` 只有 tools.zig 与编译产物。

## 影响

- 模型按描述写 `tools.read_file(...)` → Lua raise → 脚本失败（failure body 带 partial 输出），通常要再花一轮改正。
- 只改描述是零行为变更；若反过来给 `tools` 表加 per-tool 闭包，则是新增脚本面 API（要同步 tools.list() 目录、搜索、边界与文档），范围大得多。

## 方案

推荐 A（只改描述，最小）：

- 把 `or tools.read_file({path = "..."})` 删掉或换成第二个 `tools.call(...)` 例子，例如
  `Call sync tools: local r = tools.call("run_command", {command = "..."}) or tools.call("read_file", {path = "..."})`。
- 注意描述长度受 `model_tool_schema.description_max_bytes` 约束（tools.zig:842 的测试覆盖 `gated_all`，含 codemode）。

备选 B（扩面，需裁决）：

- 在 `lua_host.zig` 注册 `tools.<name>` 闭包（按注入 face 动态生成），并同步 catalog/discovery/描述与 e2e 钉住用例。与 ISSUE-73 的方向相反，不建议顺手做。

## 验收

- 描述改完 `zig build test` 绿（重点：tools.zig 的描述长度测试 + lua_host_tests）。
- 增一条钉住用例：描述文本不含 `tools.read_file`（或新文案），防止再漂。
- 真机：`./zig-out/bin/fx` 起一轮，fake gateway 让模型写 `tools.call("read_file", ...)` 能跑通；顺手确认 `tools.read_file` 现在报的是描述错误而不是 nil。

## 备注

- 无行为改动，无配置键，无 JSON 输出面变化；不涉 cli-shape 技能。

## 落地记录（2026-12-30）

- 方案 A 落地：`src/builtins/tools.zig:682` 描述改为 `or tools.call(\"read_file\", {path = \"...\"})`（描述 994 -> 1004 字节，上限 1024）。
- 新增钉住测试 `codemode description names only tools.call and tools.list on the tools table`（tools.zig 末尾）：扫描述里每个 `tools.` 后缀，只允许 `call(`/`list(`（`not tools.X` 反例豁免），防回漂。
- 验证：TDD 红（加测试后 filter 跑 1 fail）-> 绿（改描述后 exit 0）；`-Dtest-filter='description cap'` 34/34 绿；`zig fmt --check src/` 绿；`zig build` 后 `strings zig-out/bin/fx` 无 `tools.read_file`、有 `tools.call(\"read_file\"`；E2E `codemode-engine.test.ts` 5/5 绿。
- 阻塞（预存，非本 issue 引入，stash 后复现）：`zig build test` 全量在 main 上编译失败 15 处（a42f2dca67 移除 fast/ultrafast 后遗留的测试调用点：vercel_protocol.zig 4 处 `.fast`、builtins/gateway.zig 3 处、orchestrator.zig 1 处、core/input/composer_* 7 处），另有 `built-in model-facing tool contract stays byte exact` 哈希不匹配 1 处。全量绿需先清这两项。
