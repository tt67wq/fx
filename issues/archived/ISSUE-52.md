# ISSUE-52: System map 式仓库审计图（icm-architect 借鉴）

状态: closed（won't fix，T-52 讨论轮裁决，用户 2026-12-09 拍板归档）
优先级: P3（工具性，非产品行为）
来源: github.com/RinDig/icm-architect 调研（/tmp/icm-read，commit 8bc2f56）+ 用户拍板立项

## 问题

fx 仓库的「定义≠接线」教训反复出现（MEMORY 多条）：worker/conductor 找到定义就当它被使用，ghost 代码（stub、死类型、文档里不存在的函数）误导实现与评审。现有 AGENTS.md 是路由+规则，没有「名词卡+改动影响」层：改 X 会波及什么、明显像但实际不波及什么，每次都靠现场 grep。

icm-architect 的 System map 形态给了结构化方案：
- objects/ 名词卡：一句话（产品名≠代码名时双写）、load-bearing why、shape 带 path:line 引用、owns/owned-by/joins/looks-like-but-is-not、Hits/Does-not-hit 一阶影响、surfaces（谁读写）
- processes/ 动词卡：只收真实运行的移动（auth/publish/hydrate/run/promote），Input→Movement→Output 带引用
- effects/CONTEXT.md：改动影响索引（改 X 先开哪些卡），只指路不复制
- live/leftover/ghost 三宇宙分类：ghost 明确标注「不要对着它实现」
- status: verified 须带日期+commit+引用；卡片永不成为第二份 spec，源树是唯一事实源

## 讨论轮要回答的问题（T-52-discuss-a/b）

1. fx 值不值得建 map/？现有 AGENTS.md+边界脚本+TLA+ 模型已覆盖多少？增量在哪（诚实口径，别重复议题）
2. 若建：最小骨架是什么（几个 cluster、几张卡起步）？放哪（map/ vs developer-docs/）？谁维护、何时更新（每 PR？每轮 conductor？）
3. 维护成本与腐烂风险：卡片 stale 比没有卡更贵（system-map.md 自述「wrong waterfalls are more expensive than missing cards」）；fx 高频变更下如何防腐（生成 vs 手写、verified 门槛、CI 检查引用可解析？）
4. 与 codebase-onboarding 技能、jevgrep 的关系：替代、互补还是重复？
5. 不做的话，最小替代是什么（如只在 AGENTS.md 加 ghost 清单节）？

## 验收口径（若实现）

- 冷启动 agent 走 walk test：入口一跳进 map；一张卡能答「这是什么+改它波及什么」；effects 索引能答一个真实历史改动（如 T-51 config set 7 处调用面）的 Hits
- 卡片引用 path:line 全部可解析（links.py 式检查或等价 grep 验证）
- 无空 processes/effects 文件夹；ghost 分类有真实例子（如 relationship-index.bin 相关 stub）

## 风险

- 过度结构化：icm 自己的克制阶梯说「一条保存 prompt 能搞定就别建工作区」；fx 是单人 CLI 项目，五形态全套过重
- 维护负担转嫁给 conductor/worker 每轮流程

## 裁决（T-52，2026-12-09）

不建 map/。反方实测否决（conductor 抽查复现）：仓库文档 path:line 引用 26 天漂移 63%；弱检查（文件存在+行号在范围）通过率 99%，会给腐烂卡发假绿徽章；接线事故 2 次/3 周、自愈率 100%、代价 1 commit，全量测试已是免费机器核的 effects 索引；正方自己也声明完整 map 论据撑不住。裁决书 .agents/tasks/T-52-ruling.md。

替代组合：A 一次性 ghost 清单（pi2 脚本约 40 行，86 个零引用 pub 声明，生成不维护不设 CI 门，未执行）；B 缺边界的簇按需补 check-*-boundary.sh；C 事故继续 MEMORY 一行。

重开条件（任一）：① 边界脚本 ≥8 个仍跨簇误判；② 接线/ghost 事故 ≥2 次/周且一次未被测试/评审抓到；③ 有人明确认领每 PR 卡片维护。
