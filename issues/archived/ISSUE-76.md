# ISSUE-76: 本机全量测试挂点——gateway/client 本地地址监视测试

状态：closed（根因已钉：TTY stdin 真审批 prompt；修复 a67d69cdcd）
优先级：P1（阻塞本机全量验收，CI Linux 不受影响待证）
来源：T-75 讨论轮 pi1 定位 + conductor 亲跑复现（2026-12-25）

## 现象

主 test 二进制直跑（.zig-cache/o/*/test --seed=...）到 4839/10225 卡死：

```
gateway.client.test.a request whose local address leaves the machine fails at once as a lost connection...
```

40s 无进展（conductor 复现：/tmp/t75_hang_repro.txt）。该测试在 src/gateway/client.zig:2591。

## 修正旧表述

ISSUE-75.md:11 与 MEMORY 旧记录说「command_runner 段环境性挂起」——**证伪**：command_runner 113 个测试窄跑约 60s 全绿（pi1 实测）。挂点在 gateway/client 网络地址监视测试，不在 command_runner。MEMORY.md:28 的「4 次误判挂起实际 12 分钟跑完」与本次不同：本次直跑二进制 40s+ 无输出推进，且 pi1 独立复现 >200s 未完成。

## 线索

- 测试设置 local_address.test_missing = true 模拟本机地址消失，起 SilentBodyServer 后 connect loopback。
- 挂起疑似在等待「地址消失→连接判死」的监视循环，test_missing 注入路径在 macOS 上可能不触发预期分支。
- 窄跑该测试（-Dtest-filter='local address leaves the machine'）conductor 实测 cached 通过——挂起可能与前序测试状态污染或并发有关，非该测试单独必挂。

## 下一步

1. 单独冷跑该测试确认是否必挂（破缓存）。
2. 若单独不挂：二分前序测试找污染者（gateway.client 段内）。
3. 查 local_address.test_missing 在 macOS 的监视循环退出条件。
4. CI Linux 全量是否也挂：查最近 CI 记录该测试耗时。

## 单独冷跑结论（2026-12-25，用户拍板的第一步）

**单独跑不挂。** 全新 cache-dir 冷编译 + 单测 filter：

```
zig build test --cache-dir /tmp/fx76cold.xnjA -Dtest-filter='local address leaves the machine' --summary all
Build Summary: 23/23 steps succeeded; 26/26 tests passed
+- run test 26 pass (26 total) 4s MaxRSS:4M
```

（/tmp/t76_cold4.log；主 test 二进制 26 个匹配测试 4s 全过，含目标测试。）

**推论**：挂起不是该测试单独必挂，而是全量顺序跑到 4839/10225 时的状态依赖——前序测试污染（local_address.test_missing 全局、socket/fd 泄漏、或监视线程残留）或并发交互。下一步按 issue 原计划第 2 条：二分 gateway.client 段前序测试找污染者。

注意：filter 子串 'local address leaves the machine' 实际匹配 26 个测试（不止目标 1 个），二分时要按完整测试名精确过滤。


## 根因与修复（2026-12-25，二分收口）

**根因不是测试污染，是套件的 stdin 是不是 TTY。** 挂点随运行漂移（gateway.client → command_runner → cli_ask），因为多个模块的单测都会走到真实审批 prompt：

- `testPromptRunDeps`（cli_ask.zig）留用了真实默认 `permission_approval_prompt = promptRealPermissionApproval`；该函数查真实 `std.Io.File.stdin().isTty`，为真就 `takeDelimiter` 永久读 stdin（readv 挂起签名）。
- `output_mode` 默认 `.raw`，`cliPermissionPromptAllowed` 对 raw/terminal 恒 true，deps 的 TTY 探针被绕过。
- `zig build test` 用 `--listen` 管道 stdin → 恒过；直跑二进制且在 tmux（TTY stdin）→ 必挂。二分中窄过滤二进制管道下 0.01s 过、tmux 下同一二进制挂在 9/29，钉死 TTY 依赖。
- 仅补 `TestTty.no` 不够（raw 模式绕过），必须覆盖审批 prompt 本身。

**修复（a67d69cdcd）**：`testPromptRunDeps` 安装恒 `.unavailable` 的 `testNoPermissionPrompt` + `TestTty.no` 三探针；同一 commit 重钉 macOS byte-exact 契约哈希（旧 pin 停在 d269ee00eb 改 codemode 描述之前，Linux pin 未动，CI 权威）。

**验证**：
- 修复前 tmux 窄二进制挂 9/29（readv，fd0=/dev/ttys031）；修复后同环境 `All 29 tests passed. EXIT=0`。
- 修复后全量二进制 tmux TTY 直跑：10321 个测试跑完不挂（约 5 分钟，EXIT=1 仅 3 个失败）。
- 3 个失败逐一处置：byte-exact 哈希 pin 已修（窄跑 EXIT=0）；`runtime cancellation observed at the timeout deadline stays graceful`（expected Cancelled found TimeoutExpired）与 `history snapshot verify, cursor, and watermark authority`（InvalidCache）窄跑均 EXIT=0，且 zig build test 管道路径也偶发 failed without output——负载时序 flake，与本次改动无关，观察项。
- 正式 `zig build test`（管道路径）：10317 pass, 2 skip, 2 fail（即上述两个 flake）。

**遗留观察项（不阻塞关闭）**：command_runner 取消/超时临界测试与 history_snapshot InvalidCache 在负载下偶发；CI Linux 是权威门。早期 wait4 签名挂起同为 TTY 依赖路径下的子进程等待，修复后全量 TTY 直跑不再复现。
