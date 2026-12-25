# ISSUE-75: reach-based 测试选择（Blood 借鉴第 1 名）

状态：open（讨论轮）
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
