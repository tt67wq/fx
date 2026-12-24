# ISSUE-74：Lua 长字符串包内嵌代码被 [[/]] 提前截断，报错不教修法

状态：closed（2026-12-23 当日修复）

## 症状

用户高频反馈：用 Lua 沙盒包内嵌 Python/shell 时，payload 里的 `[[`（如 `list[list[int]]`）或 `]]`（numpy 索引 `a[[0]]`）被 Lua 当长字符串定界符，提前闭合或嵌套报错。Lua 原生报错（`unexpected symbol near ']'`）不指向根因，模型要猜几轮才换 `[==[`。

## 证据

近 6 天会话扫描：186 个脚本已用 `[==[`/`[=[`，135 个仍用裸 `[[`；3 例实锤截断错误（12-23 14:35 LeetCode `list[list[int]]`、15:29 内嵌 shell JSON、19:02 JS 数组惯性）。

## 修法（当日落地）

`lua_host.zig` 新增 `dupeWithBracketHint`：compile 阶段错误消息含 `near '['`/`near ']'`/`unfinished long string`/`nesting of [[` 时，追加提示「[[...]] ends at the first ]], so embedded code containing [[ or ]] breaks it; use a leveled long string [==[...]==] instead」。运行时错误与普通语法错不加提示（对偶测试钉住）。

TDD：红测先行（2 条），修后 lua host 窄跑 65/65 绿，zig build EXIT=0。

## 边界

- 只做错误提示，不改语法、不自动升级定界符（Lua 语言语义不动）。
- JS 数组惯性（`local lines = [...]`）也会命中 `near '['` 提示，提示文案对这类误报无害但不对症——量小（1 例），观察。
