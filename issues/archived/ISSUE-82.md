# ISSUE-82: /editor 命令——在 $EDITOR 里编辑指令草稿

状态: closed（76f29ed291 落地，合并见 main）
优先级: P3（长指令输入体验；现无外部编辑器路径，长 prompt 只能整段粘贴）
来源: 2026-12-28 用户问「fx怎么打开一个external editor输入指令」，核实无此功能后用户拍板「立个 issue 吧，/editor打开$EDITOR」

## 目标

`/editor` 把当前 composer 草稿写进临时文件，spawn `$VISUAL`（回落 `$EDITOR`，再回落 vi）让用户编辑，保存退出后把文件内容回填 composer（不自动提交，用户回车再发）。

## 已勘锚点

- 命令注册四件套（AGENTS.md「Adding a Command」+ fx-cli-shape skill）：`command_specs.zig` kind 枚举 + `builtins/commands.zig` spec + `cli_surface.zig` dispatch + `app_commands.zig` 实现。参照 `copy`（command_specs.zig:61）这类无参命令。
- 草稿整段替换现成通道：`app_input_runtime.textReplacementState().replace(alloc, text)`（skills-install replay 在用，app_commands.zig:3584 同款 fake）；读当前草稿走同一 runtime 的 edit_state。
- 终端让位：`src/ui/shell_runtime.zig` TerminalState.enableRawMode/disableRawMode(:125) + AlternateScreenOwner(:54)。编辑器是全屏子进程，需要：退出 alt screen（若持有）→ disableRawMode → spawn 编辑器继承 stdio → 等待退出 → 恢复 raw mode/渲染模式 → 重绘。参照三个 AlternateScreenOwner 类的进出恢复清单（composer/cursor/paste/mouse/focus/keyboard 模式）。
- spawn：`std.process.spawn(io, opts)`，编辑器命令按空格拆 argv（`$EDITOR` 可含参数如 `code -w`）；GUI 编辑器需要 `-w` 类等待 flag，文档注明。
- 临时文件：会话 tmp 或 `$FX_HOME/tmp`，退出后删；内容含用户草稿，权限 0600。

## 设计口径（实施轮细化）

1. `$EDITOR` 未设且 `$VISUAL` 未设：回落 vi；spawn 失败报 notice 不崩。
2. 编辑器非零退出：放弃回填，草稿原样保留，notice 说明。
3. 文件内容与草稿相同：静默返回。
4. 空文件保存：回填空草稿（用户清空即清空）。
5. 只在 TUI 主 composer 生效；question prompt/approval 占屏时拒绝并 notice（沿 Ctrl+G 的占屏判定模式）。
6. 回填不自动提交；undo 栈记一步（可 Ctrl+_ 回编辑前草稿；Ctrl+Z 是 suspend，不占用）。草稿非空时 `/editor` 追加在草稿末尾提交即编辑该草稿（只认尾部独立 token，中部/带参不触发）；空草稿直接 `/editor` 编辑空文件。
7. JSON 输出面：无结构化输出需求，text notice 即可（无 snapshot 则按 skill 口径确认）。

## 验收

- TDD：命令解析/dispatch 单测 + 回填单测（fake 编辑器脚本写文件退出）；E2E 用 tmux + `EDITOR=脚本` 驱动一轮真编辑回填。
- 真机：`EDITOR=vim` 手测一轮编辑回填、非零退出保留草稿、终端模式恢复无渲染残留（tmux 截屏）。
- 新 E2E 文件则 corpus/shard 注册；`/editor` 进 help 与 cli_shape_registry。

## 范围约束

- 不动 composer 编辑内核；不加配置键（$EDITOR 环境变量即配置）。
- 不动权限系统（编辑自己的草稿非敏感动作；spawn 的是用户自己指定的编辑器）。

## 落地记录（2026-12-28）

- 交互定稿（扩面裁决收窄版）：草稿末尾追加 /editor 提交 → 剥 token 留草稿直调 handler；中部/带参/paste 展开文本不触发；裸 /editor 走原 slash 路径编辑空文件。非零退出草稿天然保留。
- runExternalInteractive 改造为完整让位/恢复链（eraseCurrentFrame → restore 序列 → raw off(.FLUSH) → spawn → wait → termios 重捕 → raw on → 模式重开 → theme dirty → reset → first_frame → program_status invalidate），tape 记 editor 空洞。
- $VISUAL > $EDITOR > vi；$FX_HOME/tmp 0600 defer 删；undo Ctrl+_ 一步（prepare 参数方向修正有单测钉住）；附件拒绝；占屏拒绝含 approval 检查。
- 验收：editor 单测 55/55（worker）+ conductor 合并后 editor+render 宽扫绿；submit 新测 31/31；E2E 全文件 38/0（worker 90.27s + conductor 91.15s 各一遍）；真机 vim 三验（worker）+ conductor 独立真机一轮（draft+/editor → vim 追加 → :wq 回填 → Ctrl+_ undo → tmp 0 文件）。
- 合并冲突面：resize_tests Commands pin 35→36（两 worker 并行各自改 35，合并后 conductor 一行对齐，71/71 绿）。
- 预存失败备案：6 slash UI + 1 approval amendment 为 test-ordering 预存（stash 基线验证），非本轮引入。
- 静态门全过；全量与 CI 留远端。
