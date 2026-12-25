# ISSUE-75: reach-based 测试选择（Blood 借鉴第 1 名）

状态：closed（降级选择器已落地 98cdaea219）
优先级：P2
来源：Blood skill 阅读（2026-12-25，/Users/admin/noxus/skills/blood）；用户拍板「第 1 名进 conductor 讨论」

## 问题

blood test 的内环哲学：只跑选中测试及其可达面（reach-based selection），编辑后秒级反馈。fx 现状：

1. 全量 zig build test 本机在 command_runner 段环境性挂起（长期未根因），CI Linux 全量是唯一权威门但慢。
2. AGENTS.md 要求「跑最窄相关测试」，但选 -Dtest-filter 靠人肉记忆；选错漏测，选宽浪费。
3. build.zig:85 已有 test-filter 机制（子串匹配），缺的是「改动文件 → 受影响测试集」的自动推导。

## 已知边界（讨论轮必须核实，不要照抄本段）

- indexer（src/core/indexer/）只做文件枚举/ignore/layout，初步 grep 未见 import 图解析——「indexer 已有 import 数据」是立项时的粗估，讨论轮须实测证伪或确认。
- Zig 测试内嵌在源文件（test blocks），测试名 → 文件的映射需要解析 test "..." 声明；@import 图需要新解析器或复用编译器能力。
- 误报（多跑）无害，漏报（少跑）危险：传递闭包、comptime 分支、build.zig 依赖都是漏报源。

## 讨论轮问题（两个 worker 独立回答）

1. fx 里做 reach 选择的正确形态：独立脚本（scripts/）喂 test-filter？还是 fx 内建工具？还是不做（人肉+CI 已够）？
2. import 图从哪来：手写 Zig import 解析（@import 字符串字面量为主，成本？）vs zig 编译器导出 vs 粗粒度目录映射（src/core/X/** → 对应测试名关键词）？
3. 漏报风险怎么兜底：讨论保守规则（如改动 shared/ 直接全量）；给出「哪些改动必须全量」清单。
4. 收益量化：本机窄跑 vs 全量的时间差实测；conductor 派发场景（worker 验收命令）能省多少。
5. 与既有 -Dtest-filter 陷阱（MEMORY：0-tests 假绿）如何协同：选中集为空时必须报错而非假绿。

## 验收口径（若裁决做）

- 改动 1 个 src 文件，工具输出的测试集覆盖所有直接+1-hop 受影响测试（人工抽查 3 例）。
- 空集报错退出非 0。
- 不改 indexer 边界（no-process 纪律）；若需 import 解析放 scripts/ 或新模块。

## 裁决节（2026-12-25，T-75-ruling.md）

- 完整 reach（import 图+传递闭包+fx 内建）：won't-fix。92% 文件全闭包 ≥50% 总测试（双方独立实测互证）；filter 不省编译（22-25s compile exe 主导）；信任错位风险（T-51 假绿变体）。
- 降级做：scripts/select_tests.py ~90-120 行（pi2 形态 + pi1 三层兜底）：文件名 stem filter、强制全量清单（shared/、build.zig、main.zig、app/、>3 文件、删除/重命名、非字面量 import）、零命中 exit 2、执行包装 summary 计数校验、冷缓存默认。src/ 零改动。
- 附带产出：本机全量挂点定位到 gateway/client.zig:2591（conductor 亲跑复现 4839/10225 卡死），另立 ISSUE-76；「command_runner 段挂起」旧表述证伪。
- 双方 proposal 与裁决书存 .agents/tasks/T-75-discuss-a|b/ 与 T-75-ruling.md。

## 落地记录（2026-12-25，用户拍板后实现）

- scripts/select_tests.py（~130 行）+ scripts/tests/test_select_tests.py（18 测试）：文件名 stem filter、强制全量清单（shared/、app/、session_manager/、build.zig、main.zig、>3 文件、跨顶级模块、缺失/删除 fail-closed）、零命中 exit 2、--run 执行包装 summary 守门（旁路 25 测试地板 + skipped 口径 + 全缓存 fail-closed）、冷缓存默认 / --warm 标注非权威。
- TDD 红先行（模块不存在 errors=1）→ 18/18 绿；真机验证：冷跑 wildmatch exit 0（295/300, 5 skipped）、假绿日志被守门拒绝、缺失文件 exit 3、shared exit 3。
- src/ 零改动，indexer 不动，build.zig 不动。
- 本机全量挂点另立 ISSUE-76（单独冷跑不挂已证，需前序状态）。
