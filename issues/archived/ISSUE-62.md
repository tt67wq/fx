# ISSUE-62: read_tool_result 拒绝未知参数并提供纯文本输出

状态: open（小修 A 已实现并真机验证；小修 B 纯文本输出 deferred，需单独设计共享包装符）
优先级: P2（中等收益：减少 codemode 失败与解析陷阱）
来源: 2026-12-18 近 7 天 session 演进点挖掘（排名第 2）

## 问题

7 天内 145 次 codemode 失败，分三类：引号转义 64、API 用错 29、rtr offset 误用 65。其中 read_tool_result 有两个具体缺陷：

1. 对未知 key 静默忽略而非报错。模型传错参数（如 offset 别名）得不到反馈，反复重试。
2. 输出裹尖括号包装符（XML 风格 path/content 标签），造成下游解析陷阱。

## 方案

- 小修 A：read_tool_result 拒绝未知参数（或接受 offset 作为别名），返回明确错误而非静默忽略。
- 小修 B：提供纯文本输出选项，避开包装符解析陷阱。

## 验收

- 未知参数返回明确错误（红测先行）。
- 纯文本输出选项可用且不含包装符。
- 窄跑相关测试绿 + 真机驱动一次 read_tool_result。

## 备注

- 引号转义（64）与 API 用错（29）属模型侧人体工学，不在本 issue 范围；可另议提示词或 schema 改进。
- 改动量未校准，预估小到中等。

## 实现记录（小修 A：拒绝未知参数）

- 红测：read_tool_result rejects unknown argument keys，先红（未知 key 被静默接受）。
- 修复：decode 取得 args 后校验键白名单（handle/query/start_byte/byte_count/search），未知 key 返回明确错误并提示正确字段名（start_byte 即 1-based offset）。
- 窄跑：read_tool_result 55/55、tool_runtime 142/142 绿。
- 真机 e2e：codemode-output.test.ts 新增 read_tool_result rejects an unknown argument key inside the sandbox，fake gateway 驱动，断言错误含 offset 与 start_byte，4/4 过。
- 既有 3 个 codemode-output e2e 无回归。

## 小修 B（纯文本输出）deferred 原因

- 尖括号包装符是 read_file/fetch 等多工具共用的输出格式（tool_runtime.zig / read_file.zig），改它影响面大，需单独设计口径与回归面，不在本轮最小改动范围。
- 重开条件：用户明确要求纯文本输出，或包装符解析陷阱造成新的真实失败。

## 2026-12-22 修复 B 落地归档（重开条件达标后实现）

重开证据：7 天窗口（12-15..22）session 挖掘发现 17 次真实 '<' 包装符解析失败（全部 codemode 嵌套脚本，session ssGPUsx6），达到"新真实失败"重开线，用户拍板开工。

实现（opt-in，默认输出逐字节不变）：
- read_file 新增 plain: boolean（默认 false）：true 时返回原始文件文本，无行号、无 path/type/content 包装；截断哨兵 [showing …] 保留（防静默半读）。二进制/图像分支不受影响。
- read_tool_result 新增 plain: boolean：range/query 两选择器、三条存储路径（会话子能力、ephemeral、legacy 目录）与命令回放页（readAgentPage/searchAgentQuery）全部生效，true 时返回存储字节或匹配行，无 tool_result*/command_output* 包装。非 bool 拒绝并给可读错误。
- 实现走 *Options 变体 + 旧签名薄委托，全部既有调用方零改动；formatStoredResultOutput（其他工具的外置结果）不在本次范围。
- read_tool_result 顶层描述受 250 字符门约束保持原文，plain 的教学放在属性 description（"Return stored bytes or query matches without wrapper tags."）。

验证：
- TDD 红先行：2 条新测先红（read_file plain 返回包装体；rtr plain 返回包装体且伴 1 处泄漏——测试自身未释放 handle，修测试非产品泄漏）。
- 窄跑全绿：read_tool_result 52/52（+3 新：range plain、query plain、非 bool 拒绝）、read_file 62/62（+2 新：plain 全文、plain 截断哨兵）、codemode 267/267、session stores results 25/25、command replay capture 27/27、metadata schema 门（plain 属性钉死）绿。
- e2e：codemode-output.test.ts 新增 "plain output strips wrapper tags"（fake gateway 驱动真二进制，rf plain 无包装 → 外置大结果 → rtr plain range 无 tool_result 标签），5/5 EXIT=0。既有文件已分类，无需新 corpus 注册（corpus --list 校验 0）。
- zig fmt --check、check-public-surface 均 0。全量留给 CI Linux（本机 macOS 全量 command_runner 环境性挂起，既有口径）。

残留边界（记录不阻塞）：plain 输出无范围元信息（end_byte/total_bytes），调用方自负偏移记账；search 选择器（T/M/L 检索）不支持 plain，仍走包装格式。

## 2026-12-22 独立评审收口（T-62b-review，pass）

fx-pi1 独立评审 pass sha=36c129ebe6（review commit 5099588bb6，147 行报告存 .agents/tasks/T-62b-review/review.md）。三签齐：窄跑+e2e 亲验绿、评审 approve、conductor 真机验证。8 个真机边界探针（CRLF/空文件/超EOF/长行/二进制/默认格式）无 panic，stderr 干净。

非阻塞 findings 备案（无阻塞项）：
1. read_file plain 非严格原始字节：无尾换行文件被追加换行；超 2000 字符长行截断附 "... (line truncated)"。schema 措辞 "Raw file text" 相对行管线言过其实；如需真字节路径或措辞修正，重开小修。
2. query plain 口径不一致：rtr 保留 "N|" 行号前缀（测试钉死），command_replay 原样块无行号；对脚本仍是轻度解析点。
3. search 选择器 + plain:true 静默忽略，且 search 分支 decode 提前 return，plain 连 bool 校验都不经过；建议后续拒绝该组合或至少校验类型。
4. 图像/二进制 handle + plain 静默忽略（"plain 仅作用于文本"未写进属性描述）。
5. plain range 无 end_byte/total_bytes 元信息（已在落地记录）。
6. diff 8 文件 vs 任务书 6：多出为 issue 档案移动，文档非越界，备案。

## 2026-12-22 findings 1/2 小修落地

- finding 1（措辞对齐）：read_file plain 属性描述改为 "File text without line numbers or tags; lines are newline-terminated and long lines truncated."，顶层描述同步收敛为 "plain=true drops line numbers and tags."；行为不变（行管线规范化保留），metadata 测试钉死新措辞两关键短语。真字节路径不做，如需重开。
- finding 2（query plain 口径统一）：result_store plain query 去掉 "N|" 行号前缀，返回存储行原样，与 command_replay plain query 对齐；包装格式（plain=false）逐字节不变，两处代码注释记录取舍。
- TDD：双红先行（rtr 51/52、metadata 37/38 各只挂新断言）后绿；窄跑 rtr 52/52、metadata 38/38、result_store 45/45、command replay 49/49、codemode 267/267。
- e2e：plain 用例追加第 5 步真机 plain query 断言（HAS_MID/NO_LOCATOR/NO_TAG 三判定，脚本内回判定避免 150KB 长行再外置），5/5 EXIT=0。
- findings 3/4/5/6 维持备案未动。
