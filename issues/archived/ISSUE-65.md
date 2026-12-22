# ISSUE-65: 用 jev 裁决探查型循环（廉价触发器 + 疑似时判一次）

状态: closed（最小版已落地：嵌套 shell 失败穿透现有 streak 护栏，2026-12-21）
优先级: P1（2026-12-21 b2c2 实证：单会话 670 次同族调用，用户 9 次打断无效）
来源: Harness²+Jev 文章（Ling @savvy_luvvvv 12-13）对照 fx；用户报告「几百次循环还没完成」
关联: ISSUE-57（探查型循环护栏，deferred；本 issue 是其 jev 增强版）

## 问题

模型陷入反复 grep/读文件的探查型循环时无护栏，只能靠用户发现打断。现有防线都不覆盖：
- 失败连发护栏（tool_admission.zig:243，阈值 3）只管同一 shell 失败命令重复，成功的无进展循环不管。
- 链式 waiter 纪律（D60）只管等待型 sleep+tail，探查型不覆盖。
- max_agent_steps 默认 0（不限），开了也是硬截断不是收敛。

## ISSUE-57 关键数据（决定方案形态）

- 修正口径后真探查循环仅 1 段/周（83 调用、git diff 72 次、零写入）。
- 纯连发计数签名误报 90/91 = 98.9%，正常探索/批量读取也被算成循环。
- 检测真循环需命令族归一化，成本超原估，故 ISSUE-57 裁决 deferred。

## 方案：两层，jev 只做贵的那一下

核心原则：jev 不该用来数循环，该用来判要不要停。每步问 jev 不行（几百步×70–500ms+费用，延迟成本炸，单步也判不出整体打转）；疑似时问一次才对路（文章 Noul/Score 用法：判断交 jev，计数留代码）。

1. 廉价确定性触发器（代码约 30 行）：同命令族归一化连续 N 次（候选 15）+ 零写入 + 无用户输入 → 标记疑似循环。命令族归一化+零写入过滤掉正常探索，解决 ISSUE-57 的纯计数误报。
2. jev 裁决（仅触发时调一次）：把最近 K 步命令族摘要 + 有无写入 + 任务目标发给 jev，问一个 Noul「这段是否无进展地重复、该收敛/换策略」。高置信度才注入一条 context_note 提醒收敛（复用 ISSUE-47/57 的 pending_context_notes 通道，orchestrator.zig:7123 附近）。

jev 调用频率≈真循环频率（约 1 段/周），成本可忽略；判断质量远高于纯计数。jev 接入复用 typesafe_permission_reviewer.zig 模板（typesafeai/jev，TYPESAFE_API_KEY）。

## 验收口径

- 红测：构造同命令族连发+零写入达 N 次，断言恰触发一次 jev 裁决；正常探索（有写入/命令族分散）不触发。
- jev 高置信度才注入 note，且仅一条；用户输入后计数清零。
- 收益埋点：注入后模型是否收敛（连发停止/回合结束）；无收益数据按 MEMORY 教训归档。
- 真机长会话验证触发与 note 行为。

## 重开/实现条件

沿用 ISSUE-57：真探查循环 ≥3 段/周（≥15 连发+同命令族重复≥10+零写入）且 ≥1 段用户 120s 未打断。当前 1 段/周未达标。用户本次报告几百次循环可能是频率上涨新证据——先复跑 python3 /tmp/t57b_analysis.py && python3 /tmp/t57b_classify.py 确认频率再定。

## 备注

- 命令族归一化规则未细化（ISSUE-57 说成本超原估），是实现主要难点。
- jev Noul 提示词与 K 步窗口大小未设计。
- 若真循环仍 1 段/周，做了收益有限，可能归档。

## 频率复测（2026-12-20，维持 deferred）

合并会话分析 round 复跑探查循环频率（脚本 ~/.fx/scripts/session_analysis_round.py）。粗计数（同命令族连发≥15+零写入）标记 356 段/77 sessions，但**这些不是真探查循环**：粗归一化把每个 run_command/codemode shell 调用归入 SHELL/other，conductor 长任务链（跑测试/git/批量读）全被误标。ISSUE-57 已测纯计数误报 98.9%。

**重开线（≥3 真探查循环/周）无法从此计数判定**：每段需人工核「无进展重复」（同命令族+零写入+无用户输入+≥120s 未打断）。命令族归一化成本超原估（ISSUE-57 裁决难点），未设计前 65 维持 deferred。用户报告的「几百次循环」在粗计数里体现为长 streak（max 238/525），但多为 conductor 自身长任务链而非模型无进展打转，需具体 session 人工核才能定真循环频率。


## 真实循环实证（2026-12-21，session b2c2，重开条件满足）

最近 6 小时（11:32–13:36，turn 325–333）下载 gradle 陷入循环：

- 同族 curl gradle-8.11.1-all.zip 调用约 670 次（92/144/93/73/64/59/55/52/38 每轮），零写入、零进展。
- 用户每 10 分钟发「继续吧，先把 Java 装完」共 9 次，每次模型重新堆参数再试，打断无效。
- 环境根因：services.gradle.org 307 → GitHub release 下载，本机网络对 GitHub 返回 422 错误页；最简 curl 同样 422，腾讯/华为镜像 405。链路死，与参数无关。
- 模型放大器：拿到 422 不诊断网络，反而往 curl 堆不存在的 flag（--ech cascade/view-transition 等 CSS 词汇），脚本 6.7KB→7.3KB，嵌套 curl exit 2（参数错误），请求根本没发出。
- 护栏缺位根因：嵌套 run_command 失败被 codemode 成功信封包裹（外层 state=completed exit_code=0），现有 ShellExecutionFailureRetryState 只认 name=="shell" 且 status==.failure，完全看不见。

本例满足重开线：真探查循环、同族连发远超 15、零写入、用户 120s 未有效打断（9 次「继续」均无效）。且揭示比粗计数更准的廉价触发器：嵌套失败穿透到现有 streak 护栏即可，无需命令族归一化、无需 jev。

## 实现方案（最小版，用户拍板 2026-12-21）

把 codemode 嵌套 shell 失败穿透给现有 ShellExecutionFailureRetryState，复用其 3 步 streak + 文件变更重置语义：

1. NestedCallRecord 增 arguments_json（bridge 已持有 canonical.arguments_json，零分配借用）。
2. ToolExecutionResult 增 nested_shell_failures 字段；executeRegisteredTool 在 codemode 成功返回时从 host state 提取嵌套 shell 失败合成 ToolCall 列表。
3. orchestrator observe 点除现有 shell 失败外，遍历 nested_shell_failures 喂同一 streak state（同 digest 算法，跨直接/嵌套一致）。
4. 触发后走现有 finishFailedTurnWithNotice 路径，notice 文案不变。

不做：jev 裁决层（本例证明纯 streak 已够）、命令族归一化（精确 arguments 匹配已覆盖本例；参数漂移变体留重开条件）、成功无进展循环（另案）。

验收：红测（嵌套失败 3 步停、文件变更重置、直接+嵌套混合 streak 累计、成功信封不掩盖）+ FailureStreak.tla 模型同步 + 真机 fake-gateway 驱动。

## 落地记录（2026-12-21）

改动 8 文件 +249/-25：

- bridge.zig 4 处 recordNestedCall 传 canonical.arguments_json（零分配借用，bridge arena 活过脚本调用）。
- tool_runtime.zig NestedCallRecord.arguments_json + 5 参 recordNestedCall；executeRegisteredTool 在 codemode 成功信封时提取 run_command/run_script 失败记录合成 shell ToolCall 列表（ToolExecutionResult.nested_shell_failures）。
- tool_admission.zig failureDigest 提为 pub 共享，直接/嵌套同参数同 digest。
- orchestrator.zig observe 点遍历 nested_shell_failures 喂同一 streak state；触发走现有 finishFailedTurnWithNotice，notice 文案不变。
- FailureStreak.tla 注释记录嵌套等价语义（抽象不变，Cmds 按 arguments 命名）。

验证全绿：

- 红测先行：failureDigest 缺失/arguments_json 字段缺失编译红留证；修后红1/红2/红3（混合 streak+文件重置+成功不计数）、存量 shell-streak、codemode 嵌套套件、identical-failure escalation、processQueuedPrompt 全套 EXIT=0（fresh cache）。
- 编排层新测试 2 个：成功信封内同一嵌套失败 3 步停+notice 出现；无嵌套失败的信封 3 步不停。均绿。
- TLA check.sh 5 配置 ok（mutants 按设计违反）；bun failure-streak 驱动 2 pass（32 turns，9 段被护栏停）。
- zig build EXIT=0（0.0.17）；zig fmt --check、agents boundary、public surface 全 0。
- 真机 fake-gateway 驱动：gate 开 + 3 步同嵌套失败 → 第 3 步护栏停、notice 入 session log、EXIT=1、第 4 步 SHOULD_NOT_REACH 未送达。注意 fake gateway 须按「请求带 tools」区分 agent 步与 cache-warmer 步，否则计数错位（首版误判未触发的根因）。

不做（重开条件）：参数漂移变体（模型每次堆新 flag，精确 arguments 不匹配）；成功无进展循环；jev 裁决层与命令族归一化。

## 独立评审轮（2026-12-21，两轮收口）

fx-pi1（MiniMax-M4）独立评审 990f3456bf：

- 第一轮 changes-requested：B1 use-after-free——bridge 是 per-call arena，每次嵌套调用返回即 deinit，记录的 arguments_json 借用切片在 streak 读取时已悬垂（0xAA 毒化探针实证）。初版「arena 活过脚本调用」判断错误。
- 修复 00aa6be427：record_allocator（执行调用 result arena）dupe owning copy + deinitRecords 两路径 defer 释放 + 提取点再 dupe 进 result arena。红测（毒化源 buffer）先行。
- 第二轮 pass sha=00aa6be427：同形探针复跑字节正确；补探针验证提取副本存活 + 双调 deinitRecords 不双 free；GPA 无泄漏；生产 arena 路径 free 是 no-op 多一层余量；全部验收 EXIT=0。review 存档 fx-pi1 分支 2f9aabd8dd。

评审确认的后续缺口（重开条件补充，非本轮范围）：
- N1：run_script python/shell+file 的 canonical 命令内嵌随机临时目录，指纹每次不同，streak 永远到不了 3（python 脚本循环护栏失效）——python 分支已修（d5797d7317）：CanonicalCall/记录新增 streak_arguments_json 逻辑身份（language+code+原始 file 值+钳制 timeout，intent 不计），提取优先用身份；执行 argv 与安检载荷不变。真机 fake-gateway 同码 python exit-2 三步停（EXIT=1、notice 在 stderr）。shell+file 分支已修（810af27b8f）：身份条件扩为 python 或带 file，{language, code, 原始 file 值, 钳制 timeout}；shell 无 file 保持 canonical 身份。两条红测先行，真机 shell+file 同码 exit-2 三步停（EXIT=1、notice），python 场景回归仍 3 步停。
- N2：嵌套 .denied 不穿透——已修（19ffe3db29），denied 与 failure 同计。
- N3：仅 success 信封提取——已修（19ffe3db29），提取不再看信封状态；真机失败信封 3 步停验证通过。
- N4：32 槽静默溢出，b2c2 每轮 92+ 次嵌套调用正好卡在这量级，overflow 标志无人读。已修（c55903e811，B-prime 双账本）：混合 32 槽账本与正文/摘要/excerpt 全不变，另设 8 槽 failure-only 账本专供 streak 提取；cancelled 占失败槽但不计数（用户拍板）。红测先行两条，真机 40 成功嵌套 + 失败 python 三步停验证通过。残余（真机压测已证，/tmp/n4_stress.py）：A 单脚本 10 次同码失败 3 步停；B 8 个固定不同失败 + 4 同码，跨轮 streak 仍 3 步停；C 前 8 次失败每轮变身份（Date.now）+ 同码失败落槽外曾失明跑满 8 步 EXIT=0。已修（e5d560fa3e，方案一环形淘汰最旧，用户拍板）：槽满释放最旧记录副本并左移，同码失败总能入账；代价是丢最早失败的正文摘录（混合账本与 last-output excerpt 仍覆盖）。红测先行，真机 C 场景翻绿 3 步停 EXIT=1 有 notice，A/SF 回归仍 3 步停。 N4 独立评审（fx-pi1 / MiniMax-M4，review 47dab6ccf1）pass 无 blocking：fresh-cache 三套件全绿、11 探针零泄漏、4 变异有牙（提取改回混合账本恰红两条新测）、cancelled 挤占经代码核实生产不可达（入口短路 + Cancelled 不提取）、HostState 7264B 远低于哨兵；conductor 亲跑复核 31/264/29 全 EXIT=0。非阻塞：失败账本毒化守门已补（5611eca676）：读回 + 双指针不等断言，去 dupe 变异崩溃证明有牙、双调 deinit 无仓库测试（N3）、e2e 自动化仍缺（N6）。
- N8：无 bridge.call→recordNestedCall→提取 的端到端测试（host 层 owning 单测已补）。
- wasi 路径（executeWorkspaceToolCallInner）无提取点：按结构不可达关闭（用户拍板）——该路径 comptime 仅 wasi 可达且注册表强制单 shell 工具，嵌套 codemode 调用结构上不存在，无可提取对象；若未来 wasi 放开多工具需重查。

N1 python 分支独立评审（fx-pi1 / MiniMax-M4，review commit f236eb5561）：
- 判定 pass，无 blocking。身份语义 9 场景探针全绿（同码同身份、intent 不计、timeout 钳制、file 原样、shell/run_command 行为不变）；0xAA 毒化 + 双调 deinitRecords + GPA 无泄漏，去 dupe 变异探针崩溃证明有牙。
- 真机 A/B：HEAD 3 步停 EXIT=1 有 notice；身份置空等价基线 1157 步烧满预算无 notice。
- conductor 复核：codemode 264/264、shell failures 29/29、extraction 27/27 全 EXIT=0。review 存档 .agents/tasks/T-65-N1-review/review.md。
- 评审非阻塞记录（后续可选，未排期）：身份所有权无仓库测试守门——已补（85e918760c）：既有毒化测试加 streak 身份源 + 双毒化 + 读回断言，去 dupe 变异崩溃证明有牙；双调 deinitRecords 守门已补（0a7f065e58）：显式二次 deinit + 双计数清零断言，去计数重置变异 double free 证明有牙；身份语义测试已补（a1a8d46610：intent 不计入 + timeout 钳制入身份，双变异证明有牙）；三步停 e2e 已入库（d654d183e5：codemode-failure-streak.test.ts，python/shell+file/超容量三场景 3/3 EXIT=0，corpus verification-only + weight 2，ci-shards 11/11、corpus 校验、public-surface 全 0）；大 code 身份复制内存量级；OOM 静默退空已修（e5d560fa3e）：失败账本两处 dupe 失败退共享静态哨兵身份，重复 OOM 失败保守归一族触发护栏；deinit 与淘汰跳过静态字节；FailingAllocator 红测先行。混合账本 arguments_json 的退空维持现行为（正文用途，非护栏）。shell+file 缺口已修（810af27b8f）。
