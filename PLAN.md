# PLAN

所有待施工功能的唯一台账。新计划一律追加到本文件；完工即移出正文（历史看 git log 与 issues/archived/）。
每项标状态：待拍板 / 已拍板待施工 / 施工中 / 挂起（附重开条件）。

## 总览

| 项 | 状态 | 优先级 |
|---|---|---|
| orchestrator 复杂度削减（P1-P4） | P1/P2/P3 完成（ISSUE-85/86 归档）；P4 待拍板 | 长期按需，逐块抽决策纯函数 |
| 基线预存测试失败清理 | 已完成（ISSUE-88 归档，88c9cbfe6a）；history_snapshot 备案待拍板 | 根治需升 cache format_version/absentFromCaches，属产品小修 |
| full-access 审批残壳清理（两波） | ①审批 UI 全链已完成；②审批管道+评估死分支待拍板 | ②约 3,000 行需收窄 admission；remember/revoke 预核已随①删除而失效 |
| ISSUE-69 provider 原生压缩移植 | 挂起（用户拍板不管） | 重开条件见 issues/ISSUE-69.md |
| 去掉 subagent 模块 | 已完成（ISSUE-87 归档，8a5e202688） | legacy 容忍保留；clone 委托保留（非 subagent 专用） |


## 去掉 subagent 模块（方案A已拍板，施工中 ISSUE-87）

用户指令: 「PLAN新增：去掉subagent模块」。参照 MCP/fast 移除波先例。

### 影响面实测（2026-12-31）

- 核心: src/core/subagent/ 12 文件 11,158 行 + src/tools/agent/subagent.zig
- 引用面: 109 个 src 文件含 subagent（大头 core/app 17、core/agent 17、core/session 12、core/tooling 6、ui 12+）；orchestrator.zig 内 149 处
- E2E: 12 个文件涉及（多为混合文件需适配非整删）；TLA agent_runtime 驱动需核
- 会话兼容: 子会话记录在父 log + relationship-index.bin，session codec 有 subagent 事件类型——旧 session 回放兼容要留解析容忍（照 fast 波 legacy 口径）

### 方案选项（拍板用）

- A 物理移除（照 MCP 方案 2）: 删模块+工具+UI 展示+测试，orchestrator 149 处接线剥离，session 留 legacy 解析容忍。工作量最大（orchestrator 刚切完阶段，剥离面集中在 executeCallAction/finalizeStep），估一轮 conductor 多 worker
- B 隐藏工具面（照 ask/pr/issue 先例）: 模型目录不再 advertise subagent 工具，代码保留。几行级，但违背历次「一次铲干净」偏好，留死代码
- 已拍 A（2026-12-31）。worker_runtime clone 委托经核实服务主 agent 工具事件队列，非 subagent 专用——保留，P1 成果不作废（用户条件式授权未触发）

### 前置核实（开工前）

- vision.zig/ask_user_question.zig 与 subagent.zig 同目录但独立，确认不被连坐
- worker_runtime.zig（P1 刚收敛的 clone 委托）与 subagent 的耦合度——跨线程事件克隆是否只为 subagent 服务，若是可一并删（P1 成果部分作废需知悉）
- ISSUE-65 失败护栏的 nested 链是否依赖 subagent 路径（codemode nested 不依赖，须核实）

## orchestrator 复杂度削减（待拍板，2026-12-30 立案，未核实项已核完）

对象: `src/core/agent/runtime/orchestrator.zig`（13,234 行 / 284 函数 / 85 import，全仓最高）。
病灶: `processQueuedPromptLoop`（:7627，5,356 行 / 481 分支，占全文件 40%）。周边 30 个卫星文件拆的都是零件，主干七种职责（恢复/压缩/请求/收流/nudge/工具批/steering）没拆。难点在交叉场景，不在单条职责。

### P1 消灭手工拷贝点（已完成：ISSUE-85 归档，107e9a9431，三签齐）

同名字段清单现存 3 份（2026-12-30 核实）:
- `types.dupeToolResultMemory`（types.zig:1537）: 全字段 15/15，3 个生产调用点（orchestrator:3876 / parallel_execution:387 / tool_batch:207）。
- `worker_runtime.dupeToolResultMemory`（worker_runtime.zig:4609，私有窄化版）: 只拷 11/15，静默丢 review_feedback / tool_images / tool_image_handle / committed_file_presentation。ISSUE-79 只补了 nested。刻意还是遗漏未判定——动手第一件事裁定；若遗漏即活 bug。
- `applyToolResultMemory`（execution_memory.zig:1254）: 浅转发 8 字段（所有权转移语义），5 个调用点。

修法: 快照结构体自带 clone，字段只写一遍。验收: 哨兵字段红测（漏写 clone 即红）+ 现有窄测全绿。

### P2 交叉场景 TLA+ 建模（已完成：StepBoundary.tla，tests/tla/step_boundary/）

缺口: 压缩×工具批×取消、steering×收尾无模型。照 tests/tla/recovery 形态建模 + 反例断言。481 分支搬移必须有权威验收。

### P3 按阶段切主干（已完成：14 阶段函数 + 5 状态结构体，主循环 437 行）

processQueuedPromptLoop 切 prepareStep → sendRequest → consumeStream → executeBatch → finalizeStep 五阶段，共享局部变量收进 StepState。纯搬移不改行为。安全网: gateway_flow.zig 9,910 行 + P2 模型。
分支构成已核实（478 处）: 业务 81% / cancel 7% / error 守卫 7% / 可选回调 3%。「错误分支占三成可自然瘦身」已证伪，工作量按全量估。

### P4 决策抽纯函数（长期按需）

照 recovery 模式（无 I/O 无时钟无分配，step(state,event)->Plan）。候选: 该不该压缩 / 空回复催不催 / steering 接不接。

### 不做

推倒重写、换架构: 卫星边界已画对，重写作废 TLA+ 与测试锚点。

### 顺序与开工条件

P1 独立小轮 → P2+P3 同轮 conductor（TDD 红先行 + 三签 + 真机门）→ P4 按需。用户拍板后立 ISSUE 引用本文件。

## full-access 审批残壳清理（2027-01-01 立案，①已拍板开工）

前提: 权限波后 initMode 强制 .yolo，approval_prompt.isActive 恒 false / projection 恒 null（approval_prompt.zig:61/:67），审批 UI 全链生产不可达。

### ① 审批 UI 全链（已完成 2027-01-01）

删除面（实测 2027-01-01）:
- src/core/permissions/approval_amendment.zig 418 行（全仓零导入者，纯死文件）
- src/ui/footer/approval_ui.zig 2,896 行 + paint_plan/render_input/surface_frame/interaction_state 的 approval 分支
- src/ui/approval_screen.zig 2,457 行 + app_render_runtime file_approval_screen + app_lifecycle enter/leaveApprovalScreen + terminal 状态
- src/ui/footer/approval_readiness.zig 75 行
- src/core/permissions/approval_prompt.zig 370 行 + approval_decision.zig 381 行 + Agent.approval_prompt 字段 + app_worker_runtime sync 块 + app_input_runtime approval 按键臂
- 接触面 32 个 src 文件（含测试）

保留（安全边界，与模式无关）: safe_git/direct_command 解析与 repo-config 钩子关闭、command_effect 免审计划、session codec grants/rules 解析容忍、permission_mode/--yolo 配置壳。

落地记录: 红测守门 ca46010097（agents 不得复活审批 prompt）；src 删除+接触面收窄，/permissions remember/revoke 与面板行一并删除；E2E 适配含 --profile main 启动点补齐、Commands 35→36 期望修正、状态行 auto→full access 文案、19 条分类器测试与 auto-mode-reliability 删除（corpus/weights 同步清理）。验证: zig build/fmt/public-surface/四边界/corpus 全 0；tui-resume 75 条全绿（74+1 单跑）、tui-resize 54/0、navigation 39/0、decision-prompts 32/0、file-tool-permissions 2/0；真机 tmux 驱动 /help、/quit 正常。备案: tui-performance skills 3 条在基线 ca46010097 同样失败（预存债，非本波回归）。

### ② 审批请求管道+评估死分支（已落地 2027-01-01，4ac95e95c1 + e812470612 推双远端）

已核可达性（2027-01-01）: resolveFileMutationPreflightAdmission 把所有 preflight 结果折叠为 .resolved(.once)，FileMutationAdmission.prompt 臂（tool_admission.zig:807-851）生产不可达；生产 preflight 请求全部 permission_mode=.yolo + can_prompt=false（tool_admission.zig:622/:624），.ask/.auto+can_prompt=true 仅存在于测试。remember/revoke 已随波①删除。

删除面: permission_prompter.zig 83 行 + Input.permission_prompter + workerPrompter/requestWorkerPermission + FileMutationAdmission.prompt 臂 + worker requestPermissionBlocking 三件套与 pending_permission_* 状态机（~118 处引用）+ app 侧 submitPermissionResponse 转发/Fake 字段 + permission_request.zig 750 行（ui paint_plan/surface_frame 死导入一并清）+ permissions.zig 非 yolo 求值分支。红测守门: d1c3d90c37（Input 不得携带 permission_prompter）。

已删（beb007009b + 本批）: Input.permission_prompter 与 prompt 臂、workerPrompter/requestWorkerPermission、worker requestPermissionBlocking 三件套/pending_permission_* 状态机/submit 转发/cancelApprovalTurn/requestTurnCancel、permission_prompter.zig(83)+permission_request.zig(750)、formatApprovalCommand（零调用）、snapshotState 改不可失败。附带清偿 48 条基线预存测试编译债（陈旧参数数+ask→full access 金样）与波①漏改的 app_lifecycle 全屏金样（1049 4→3、鼠标 1→0，审批 handoff 腿已删）。

保留（本轮核实后有意保留）: session codec grants/rules 解析容忍、permission_mode/--yolo 兼容壳、--prompt-permissions 解析为 no-op、cli finishCliPermissionOutcome 指引（permission_required 真实可达：configured deny）、safe_git/command_effect、ResizeApprovalInterlock（resize 信号路径 main.zig:383/4074 在用；claim/releaseAffirmative 无生产调用者，暂留）、preparePermissionStateAction（main.zig:2053 wrapper 无生产调用者，但 3 条身份测试与 deny 语义测试依赖，暂留）、.always 授予机器（生产 admission 只产 .once/.deny/.policy_denied/.permission_required；.always 仅测试 fake 可达，orchestrator 授予分支与 session_grant 事件链暂留，后续可立案）。

## 历史（已完工，仅存目）

- T-23b codemode 超时部分输出/预算/轮询引导方案（2026-11-19，ISSUE-23 已闭归档；原 plan.md 333 行全文见 git 历史 6b3897d68c。QuickJS 时代产物，引擎已换 Lua，锚点失效，不再维护）。

波②落地记录（2027-01-01）: 主删 commit 4ac95e95c1（18 files +136/−1142，含 permission_prompter.zig 83 行 + permission_request.zig 750 行物理删除、worker 阻塞三件套/pending 状态机/submit 链/cancelApprovalTurn、formatApprovalCommand 零调用函数、48 条基线预存测试编译债清偿）；金样收尾 e812470612（buildHintLine 全部 pin initTheme + styled full-access 期望、宽度 25→33、app_lifecycle 1049 4→3/鼠标 1→0）。验证: zig build/fmt/surface/四边界/corpus 全 0；窄跑 worker_runtime 243/243、app_input_runtime 373/373、escape 164/164、identity 20/20、guard 18/18 全绿；E2E tui-permissions 10/0、tui-command-permissions 22/0 EXIT=0、codemode-admission 33/0 EXIT=0；真机 tmux 驱动 /stats//quit 干净。全量 zig build test 最后一轮（fullE）仍在 detached tmux 跑，EXIT 落 /tmp/w2_fullE.log；上一轮 fullD 9103 pass/4 fail，其中 2 条已修（lightning 宽度、over-capacity 金样），另 2 条（tool_contracts writer、history_snapshot）单跑均绿，属负载崩溃/已备案 flake（O318）。
