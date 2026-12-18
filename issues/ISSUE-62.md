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
