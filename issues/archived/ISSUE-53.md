# ISSUE-53: conductor 回报/check 产物 pass-fail 首行约定（icm-architect 借鉴）

状态: closed（2026-12-18 落地于 conductor skill）
优先级: P3（流程规范，非产品代码）
来源: github.com/RinDig/icm-architect 调研（/tmp/icm-read，commit 8bc2f56）+ 用户拍板立项

## 问题

conductor 轮的 worker 回报与评审产物格式自由：done 一行文本、review.md 结构随 worker 发挥。核验时 conductor 要通读全文找结论，且多次踩坑（MEMORY：worker 报告须附 exit code、空日志声明绿属报告不规范、声明级锚点须逐条核）。

icm-architect 的 check 约定给了最小结构：
- 每步止于一个 check（人/脚本/小模型），非人检查写 check.md  beside 产物
- 首行严格 `pass` 或 `fail: <why>`，fail 停线，错误不向下游放大
- 检查是具体动作（谁读什么/跑什么命令），不是模糊的「review」

## 讨论轮要回答的问题（T-52-discuss-a/b）

1. 把首行 pass/fail 约定引入 conductor 哪些产物？候选：worker done 回报行、review.md、test-report.md、全量测试日志摘要。逐个评估收益与改动面（conductor skill 文本 vs fx 仓库内约定）
2. 机器可核验性：首行 pass 但正文证据缺失怎么办（T-51 教训：声明≠事实）？pass 的必要条件清单（exit code、SHA、锚点）要不要进首行格式（如 `pass sha=<sha> exit=0`）？
3. 与现有三签门（acceptance_cmd exit 0 ∧ test-report PASS ∧ review approve+SHA）的关系：是收紧格式还是新增门？会不会只是把已有纪律换个写法（诚实评估增量）
4. fail 停线语义在 conductor DAG 里怎么落：fail 回报触发什么（重派？blocked？落 issue?）
5. 改动落点：conductor skill 是 ~/.claude/skills/ 用户资产，fx 仓库只能改 .agents/tasks/ 契约模板与 MEMORY 约定——边界怎么划

## 验收口径（若实现）

- 下一轮 conductor 派发即用新格式，conductor 核验只读首行+抽查证据即可判 pass/fail
- 一次真实 fail 案例走停线路径（不放大到下游）
- 格式不增加 worker 负担（一行约定，不是新报告模板）

## 风险

- 形式主义：首行 pass 容易写，证据造假同样容易；约定须配「pass 必要条件」否则只是装饰
- skill 资产与仓库约定的双写漂移（一个事实一个家）

## 裁决（T-52，2026-12-09）

双方共识做最小形态，用户拍板缓做。方案已定，重开即执行：
1. conductor skill templates/task.md.example 加一行：review.md / test-report.md 首行 `pass sha=<被审 SHA> exit=<验收 exit code>` 或 `fail: <why>`
2. recover.py 约 10 行：artifact_ok 通过后读首行，fail → REDISPATCH 带原因；存在性兜底路径同样读首行
3. 回报行不改（已自发收敛）；fx 仓库零改动；约定单一事实源放 conductor skill

真洞（conductor 逐行核实）：recover.py:28-36 artifact_ok 存在性兜底 + :84-92 FINAL_SIGN——changes-requested 的 review.md 只要存在于分支就会被补签。pass 必要条件：全量 exit code（窄跑不算）、SHA 匹配、证据日志存在。首行只是早信号，三签门不松。裁决书 .agents/tasks/T-52-ruling.md。


## 修复记录（2026-12-18）

落点重定位：原裁决引用的 recover.py 已不存在（当前 conductor skill 是 jev.py 版，scripts/ 只有 jev.py，崩溃恢复改成 SKILL.md prose）。真洞现对应 SKILL.md「崩溃恢复①」——artifacts SHA 齐 + acceptance 绿就补签 done，绕过三签里的 review approve，changes-requested 的 review.md 仅凭存在被补签。

修复（conductor skill 用户资产，fx 仓库零代码改动）：
1. SKILL.md:80 崩溃恢复①收紧：acceptance 绿且 review.md 首行 `pass sha=<被审 SHA>`（非 fail/changes-requested）才补签 done；首行 fail 或缺失 → 不补签，重派评审。
2. templates/task.md.example 加首行约定：review.md / test-report.md 首行 `pass sha=<SHA> exit=<code>` 或 `fail: <why>`；pass 必要条件全量 exit 0（窄跑不算）、SHA 匹配、证据日志存在；首行只是早信号，三签门不松。

验收：下一轮 conductor 派发即用新格式；一次真实 fail 走停线。原 recover.py 约 10 行方案作废（资产已重构）。
