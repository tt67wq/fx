# ISSUE-77: 单个长 session 磁盘瘦身（slim fork + `fx session slim`）

状态：open（方案 A 实现轮进行中）
优先级：P1（用户核心场景：long-run 单会话磁盘无限增长，/compact 不回收任何字节）
来源：2026-12-26 会话内实测分析（用户原话：「但是我用的最多的场景就是long-run session，我需要单个长session瘦身的方案，其他的旧session回收暂时不用考虑」「按 A 开工，先立 issue。」）

## 用户原话

> 但是我用的最多的场景就是long-run session，我需要单个长session瘦身的方案，其他的旧session回收暂时不用考虑
>
> 按 A 开工，先立 issue。

## 问题与实测证据

fx 的 v2 会话存储是纯 append-only（D48）：`/compact` 只追加 `compacted` 行，从不改写 `log.jsonl`；blobs 从不删除（session_adapter.zig:1247）。删除旧会话的 API（`Manager.delete`）已存在但没有任何用户入口。旧 session 批量回收明确不在本 issue 范围。

实测最大长会话 `ANHA5EBOvjUC`（约 259MB，log 135.8MB / 35425 行 + blobs 123.4MB）：

- `snapshot` 行 571 条共 89.3MB（65.8%），中位数 150KB，大头是每条快照内嵌 `codemode_store` 全文（中位数 268KB/条）。
- 70 条 `compacted` 行共 9.5MB，只有最新一条对 resume 有用。
- 最新一次压缩的 `keep_from_turn` 对应 `turn_started` 在字节偏移 133.13MB（占 log 的 98.1%），之后只剩 2.64MB。
- `restoreFrom`（session_adapter.zig:4374）恢复时从 `compaction_offset` 直接跳到 `keep_from_turn` 的 `turn_started`，保留起点之前的 133MB 恢复时根本不读。
- 123.4MB blob 里只有约 6.5–7.4MB（139 个）被保留段行的 `blobs` 引用；其余约 116MB 只在被丢弃的旧 log 行的 `blobs` 里出现，是死 blob。

## 方案 A：派生瘦身副本（不改原会话，新 id）

新开一个根会话，只写入：最新状态快照（含最新 `compacted` 行的重放，使 `state.compaction_offset` / `last_compaction_seq` 指向新 log 的真实位置）+ 从 `keep_from_turn` 起的保留段行；blob 只链接/复制新 log 实际引用的那批。原会话一个字节不动；用户验证副本可正常 resume 后自行决定是否删除旧会话。

本例预期结果：259MB → 约 10MB（log 约 2.9MB + blob 约 6.5–7.4MB）。

### 明确不做（防范围膨胀）

- 不做原地重写同一 session id（那是方案 B，留作后续可选）。
- 不自动删除源会话，不做任何旧 session 批量回收。
- 不改现有 `openFork` 的语义（`Fork.tla` 建模了它的 2..S 前缀复制与全量 blob 硬链接）；slim 走独立入口。
- 不改普通 fork 菜单；入口为 CLI `fx session slim <id> [--json]`（与 `fx session recover <id>` 同构）。
- 不带 Ctrl+O 全量转录（保留最新压缩摘要 + 保留轮次；压缩前旧轮次不带入副本）。
- 不继承源会话的 `children`（子 agent 列表）与未结轮子状态清单，避免副本对源子会话产生悬挂引用。

## 技术契约

### 1. Manager 层：`Manager.openSlim(options: SlimOptions) OpenError!Session`

- `SlimOptions = struct { source: []const u8, workspace: ?[]const u8 = null, host: Host = .ask }`（`workspace` null 时用源会话的 workspace）。
- 源会话必须存在、为 root（子会话返回 `error.ChildSession` 或 `NotFound`，与 `openFork` 口径一致）。源会话可以正被其他进程持有打开（只读打开源 `log.jsonl`，与 `openFork`/`recover` 相同），但不能依赖内存 held 未落盘行（只读已落盘 `lastLineEnd` 内的完整行）。
- 找源会话最新一条 `compacted` 行：
  - 没有 `compacted` 行 → 返回 `error.NoCompaction`（未压缩过的会话不瘦身；调用方原样提示「session has no compaction yet」）。
  - 从最新 `compacted` 行的 `data`（JSON，`{"summary":..., "keep_from_turn":?u64, "keep_tool_steps":..., "keep_steering":...}`）解析 `keep_from_turn`。
  - 在源 log 中定位复制起点 `keep_off`：若 `keep_from_turn` 非 null，为该行之后（含向前回查？必须与 `findTurnStart` 口径一致：`restoreFrom` 从 `compaction` 游标向后 `.backward` 找 `turn_started(turn == keep_from_turn)`）找到的最近一条 `turn_started(turn == keep_from_turn)` 的行偏移（实测它通常略小于 `compaction_offset`）；若 `keep_from_turn` 为 null，`keep_off` 即该最新 `compacted` 行的偏移。
- 新会话在 staging 目录构建，原子发布（复用 `stage`/`publishRename`/`Log` 机制，与 `openFork` 同级安全）：
  - line 1：`session_created`（新 id，`forked_from = .{ .id = source, .seq = 1 }` 或 0/null 由实现按 schema 合法取值；`role = .root`）。
  - line 2：一条 `.snapshot`，内容为源会话当前 fold 好的 `state` 克隆，但 **`compaction_offset = null`、`last_compaction_seq = null`、`open_turn = null`**，且 `clearChildren`（`children = empty`）。这样 settings / permissions / usage / `codemode_store` 一次性完整带入，无需复制几千行 `set` / `codemode_store`。
  - 设置 blob 引用：从源 log 取每个非 null `setting_fields` 的**最新一条 `set` 行**，若其 `blobs` 非空，将这些 hash 加入待链接集合（不重复写这些 `set` 行，值已在 snapshot state 里；也可以选择在 snapshot 后重写这些 `set` 行，二选一，但链接集合必须覆盖它们的 `blobs`）。
  - 从 `keep_off` 起到源 log 最后一个完整行末尾：复制 `.item`、`.turn_started`、`.turn_committed`、`.turn_interrupted`、`.child_*`（若保留段含子事件也原样复制）行，以及**且仅保留最新那一条 `.compacted` 行**（保持它在保留段里的原相对位置）；跳过其它所有 `.snapshot`、旧 `.compacted`、`.closed`、`codemode_store`（已在 snapshot state）与 `set`（已在 snapshot state）行。
    - 每行用 `schema.parseBody` 解析原 `body` 后 `frameMarked` 重新编号 seq（严格从 3 连续递增），`ts` 保留原 `ts_ms`；这样 crc 合法、`seq` 连续（`Scanner` 要求 seq 连续）、`compacted` 行的 `data` JSON 逐字节不变。
    - 收集所有实际写入行的 `body.blobRefs()` 加入待链接集合。
  - 若快照（line 2）本身含有 `compaction_offset` 等旧偏移，已在上面置 null；新 log fold 应用那条重写的 `compacted` 行时，`fold.apply` 会自动把 `state.compaction_offset` 和 `last_compaction_seq` 设为新 log 里该行的真实 offset 和 seq。
  - 若新 log 的 fold 后 `state.open_turn` 非 null（保留段包含未关闭 turn）：保留原状即可，`resume` 会按现有「中断未结轮」逻辑恢复。
  - **blob 链接**：只把待链接集合里的 hash 从源 `blobs/` 目录链接到新 staging `blobs/`（硬链接优先 `link`，跨设备失败回退复制，与现有 `linkBlobs` 回退一致），链接后校验每个文件确实存在；跳过集合中多余或源目录不存在的 hash 视为源损坏——若被保留行引用的 blob 在源目录缺失，返回 `error.Corrupt`（与 `findForkPoint` 的 `blobIsWhole` 检查一致），绝不发布引用缺失 blob 的副本。
  - staging 发布、fsync、目录锁与 `updateIndexAs(.published)` 与 `openFork` 一致。发布后新会话可直接 `openResume` / `restore`。

### 2. Adapter 层：`session_adapter.slim(store: *Store, alloc: Allocator, id: []const u8) !Slimmed`

- 返回结构：`Slimmed = struct { id: []u8, history_len: usize, source_bytes: u64, slim_bytes: u64, files_complete: bool, pub fn deinit(...) void }`（`source_bytes` 为源 `log.jsonl` + `blobs` 大小，`slim_bytes` 为新目录对应大小；用于 CLI 展示瘦身前后字节数）。
- 内部调 `store.manager.openSlim(...)`，随后用 `restoreFrom` 验证副本能正常 restore 出历史（`history_len`），`close()` 副本；`copyFiles` 复制 side files（`store.copyFiles(id, copy_id)` 与 `recover` 一致）。
- 设置副本 title：在源 title 基础上标记（例如 `slim: <原title>` 或直接保留原名，实现自定但需非空安全）。

### 3. CLI：`fx session slim <id> [--json]`

- 严格按 `fx session recover` 模式扩展（fx-cli-shape：动作子命令 + `<id>` 位置参数 + `--json`，不加新 flag、不加新 env）。
- `src/builtins/commands.zig`：`session` 的 `.usage` 增加 `| session slim <id> [--json]`，`session_subcommands` 增加 `.{ .usage = "slim <id>", .description = "Copy a compacted session into a smaller new session" }`（options 复用 `session_options` 或对应 `--json`）。
- `src/core/cli/cli_surface.zig`：`.session` 分支在 `"recover"` 旁识别 `"slim"`，解析 `<id>` 与 `--json`（缺 id / 多位置参数 / 未知 flag → `writeUsageOrJsonError`，与 recover 相同）；`runSessionSlim` 打开 `session_adapter.Store.openFromEnv`、调用 `session_adapter.slim`、用 `output_contracts` 的新 `SessionSlimSnapshot` 同时渲染 text 与 JSON（text 至少打印新 session id、前后字节数和 resume 命令提示）。
- 错误映射：源不存在 → 与 `recover` 相同的 `SessionNotFound` 处理；无压缩点（`NoCompaction`）→ 非零退出 + 清晰错误文本/JSON error，不创建任何目录残留（staging 失败必须清理 `.tmp`）。
- `src/core/session/session_store.zig` 或 `output_contracts.zig` 中 snapshot 类型的字段命名 snake_case（`source_session_id`、`slim_session_id`、`history_len`、`source_bytes`、`slim_bytes`）。

### 4. TLA+ 与测试门

- 现有 `openFork` 不改，`Fork.tla` 原模型不变；slim 的核心安全属性「新 log 引用的每个 blob 在新会话 `blobs/` 中存在」「副本恢复历史 == 源会话最新压缩后的恢复历史」「源会话不受任何影响」用 Zig 单元测试 + 真实二进制 E2E 钉死。若实现选择了与 `Fork.tla` 共用的 `openFork` 分支而非独立函数，则必须同步更新 `Fork.tla` 并跑 `tests/tla/session_manager/check.sh Fork`（不允许破坏既有 Fork 模型检查）。

## 验收门（三签依据）

1. **红测先行**：conductor 写的失败测试在基线上按预期失败（接口缺失以 stub 编译通过但断言失败的方式呈现），worker 不得删改/放宽红测断言（可在 PR 说明中证明测试本身有误并经 conductor 同意）。
2. **manager 单测**（放 `src/core/session_manager/api.zig` 或 `session.zig`）：
   - 多轮对话 + 中途 compact（含 `keep_from_turn` 非 null 与 null 两种）+ 大 blob（旧轮次 blob 不被保留段引用）+ `set` 设置（title/prefs/permissions/`codemode_store` 写一条增量）→ `openSlim`：
     - 副本 `restore`/`state` 后 `compaction_offset` 非 null 且指向新 log 中真实存在的 `compacted` 行（`read` 该 offset 处条目 kind == `.compacted`）；
     - 副本 log 字节数显著小于源 log；副本 `blobs/` 目录文件数等于保留段+设置引用数（未被引用的源 blob 不在副本 `blobs/` 目录中）；
     - 源会话目录、log、blobs 完全未变，源会话仍可同时打开追加新轮次；
     - 无 `compacted` 行的会话调 `openSlim` 返回 `error.NoCompaction` 且 `root` 下不留新目录或 `.tmp` 残留。
3. **adapter + 真实 restore 测试**（`src/core/session/session_adapter.zig`）：`slim` 副本 `restore` 出的 history（摘要 + 保留轮次文本）与源会话 `restore` 出的 history 完全一致；`codemode_store`、title、permissions/usage 等设置保留；副本可被 `resumeSession` 正常打开并追加新 turn。
4. **CLI 测试**：`parse` 层单测（缺 id 拒绝、`--json` 接受）+ 真二进制 E2E 放已注册的 `tests/e2e/sessions.test.ts`（不新建 E2E 文件，避免改 corpus/weights；若新建必须同步 `scripts/pgso/corpus.json` 和 `tests/e2e/ci-shard-weights.json`）。E2E 用 `fx ask` 造多轮+blob，跑 `fx session slim <id> --json` 断言退出码 0、新 id != 旧 id、副本目录小于源目录，再 `fx ask --resume <new-id>` 能基于摘要继续对话。
5. **聚焦测试命令**（在 worker worktree 根目录执行，必须 `EXIT=0`）：
   `zig build test -Dtest-filter="slim" --summary all`（或 `-Dtest-filter=session slim`，以测试名统一含 `slim` 为准；且输出显示的测试数必须 >0，不接受 0 测试假绿）。
6. `zig fmt --check` 对改动的 `.zig` 文件通过；`git diff --name-only main` 不超出 ownership。
7. 产物走 git commit；交卷前跑 `python3 /Users/admin/.claude/skills/conductor/scripts/jev.py precheck <task包目录>`。
