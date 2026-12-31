# T-85-impl test-report

## 结论

worker 私有窄化版判定为**遗漏**（非刻意窄化），已收敛到共享 `types.dupeToolResultMemory` / `types.freeToolResultMemory`。红测转绿，全部验收命令通过。

## 窄化裁定（任务第一件事）

裁定：**遗漏**。依据：

1. **无排除理由注释。** 私有版唯一的注释是 ISSUE-79 补 `nested_calls` 的增量修补说明（原 worker_runtime.zig:4626-4627），与 ISSUE-79「nested 也是这么丢的」同一模式：字段清单靠事后逐个补，从未写下"这 4 个字段在 worker 路径不需要"的设计声明。
2. **克隆服务的是通用跨线程事件通道，不是图片无关的专用路径。** 调用链：
   - `src/core/app/app_worker_runtime.zig:770-776` `pushToolLifecycle` → `pushEvent`
   - `src/core/agent/worker_runtime.zig:900` `pushEvent` → `dupeWorkerEvent`
   - `src/core/agent/worker_runtime.zig:4385-4386` `.tool_lifecycle` → `dupeToolLifecycleEvent`
   - `src/core/agent/worker_runtime.zig:4553` terminal 分支克隆 `result_memory`（本次收敛点）
   该通道对主 agent 与 subagent 的任意工具结果统一使用（`src/core/app/app_callbacks.zig:357` 绑定 `push_tool_lifecycle`），事件里带什么字段由生产端决定，克隆端无权静默裁剪。
3. **消费端确实读被丢字段的同族数据。** UI 终端消费在 `src/ui/transcript/runtime.zig:6885-6901`（`prepareToolDetailTerminal`）读 `output_handle`/`command_output_replay`/`nested_calls`/`command_process_presentation`；当前 detail 视图路径未直接读那 4 个字段，但展示层的持久化结果路径读它们（`src/core/agent/runtime/tool_presentation.zig:791,843` 读 `tool_image_handle`；`src/core/app/app_session_runtime.zig:3941` 读 `committed_file_presentation`；`src/core/session/session_event.zig:385` 读 `review_feedback`）。没有任何证据表明事件通道将来也不需要它们，而保留窄化需要逐字段理由——找不到，按任务默认假设收敛。
4. 测试捕获端（`src/core/agent/runtime/tool_presentation.zig:1713-1715`、`tests/support.zig`）复用同一 clone 做全保真断言，窄化会让捕获静默失真。

## 改动清单

- `src/core/agent/worker_runtime.zig`：
  - `dupeToolResultMemory`（原 :4609，手工 11/15 字段清单）改为保留 `?T` 包装语义（null 进 null 出）后委托 `types.dupeToolResultMemory`，附 ISSUE-85 注释说明字段清单单点在 types.zig。
  - `freeToolResultMemory`（原 :4648）同法委托 `types.freeToolResultMemory`。
  - 净删 ~50 行手工清单。两条哨兵测试与既有测试**未改一字**。
- `src/core/shared/types.zig`：无改动（共享版本来全字段，哨兵已绿）。
- `applyToolResultMemory`（execution_memory.zig:1254）：所有权转移语义，按任务保留不动。其余 `dupeToolResultMemory` 生产调用点（orchestrator.zig:3876、parallel_execution.zig:387、tool_batch.zig:207）本就调共享版，无需适配。grep 全仓确认再无第二份手工 dupe 清单（`makePersistedToolResult` 是到另一类型 PersistedToolResult 的映射，非同名 clone，不在本任务范围）。

## 红证据（基线复跑，改动前，HEAD=eca23d896e）

命令：`zig build test -Dtest-filter='dupeToolResultMemory' -Dtest-filter='tool result memory clone' -Dtest-filter='applyToolResultMemory' --summary all`

```
Build Summary: 20/22 steps succeeded (1 failed); 44/45 tests passed (1 failed)
+- run test 23 pass, 1 fail (24 total)
```

失败即 worker 哨兵 `tool result memory clone keeps every field, not a narrowed subset`（读 null panic）。测试数 45 > 0，非假绿。

## 绿证据（改动后）

同一验收命令：

```
Build Summary: 22/22 steps succeeded; 30/30 tests passed
+- run test 24 pass (24 total)
```

退出码 0，0 failed（其余 15 个测试为红跑同编译产物的 cached 通过项）。测试数 30 > 0。

- `zig fmt --check src/`：通过（退出码 0）。
- `zig build`：通过（退出码 0），`./zig-out/bin/fx --version` → `0.0.17`，退出码 0，stderr 干净。

## 真机 worker 路径（built binary，确定性 fake gateway）

均用本 checkout `./zig-out/bin/fx`（eval-helpers FX_BIN 指向 zig-out/bin/fx），`env -u FX_HOME FX_SOUND=0`，PATH 前置 ~/.asdf/shims、ASDF_PYTHON_VERSION=3.15.0：

```
cd tests/e2e && bun test gateway-stream-lifecycle.test.ts -t 'ask fake Gateway exercises named subagents'
(pass) ask fake Gateway exercises named subagents, each message answered by its report [345.61ms]
1 pass, 0 fail

cd tests/e2e && bun test file-tool-paths.test.ts -t 'read_file attaches a workspace image inline for a vision model'
(pass) read_file attaches a workspace image inline for a vision model [53.80ms]
(pass) read_file attaches a workspace image inline for a vision model without file input [59.30ms]
2 pass, 0 fail
```

subagent worker 事件克隆路径与工具图片路径真机通过。
