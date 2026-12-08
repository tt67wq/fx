# ISSUE-48: MCP 无存储回退面工具结果只保头丢尾（FreeHand 借鉴候选 2 残余缺口）

状态: closed（已修复合入 main，commit 1135982da，红 944f00d55）
优先级: P3
来源: T-46 讨论轮正方逐面核对（.agents/tasks/T-46-discuss-a/proposal.md Q7/Q8）

## 问题

fx 主路径工具结果已全部「保两端+全量指路」（run_command/codemode/MCP 有存储/通用兜底）。唯一缺口：MCP 无会话存储回退面（fx ask --no-save 等一次性问答，cli_ask.zig:915-921 sessionChildCapability 返回 null）走 tool_result_limits.truncateText（tool_result_limits.zig:126-142），只保头+marker，丢尾且无取回路径。

## 方案

把 mcp/tool_result.zig:278 附近的 truncateText 调用换成 text_utils.writeHeadTailOmittedBounded。注意该处在预算二分循环内（conductor 复核），不是简单换一行，需保持二分语义。~10 行 + 一条红测。

## 验收口径

红测：无存储 MCP 结果超限时输出含头尾两端+省略标记；二分预算语义不变。

## 备注

低频低危场景（--no-save 一次性问答），缓做不阻塞。共享 truncateText 其余调用方输出小或支持字节范围，不构成缺口，不动。

## 修复记录（2026-12-08）

serialize_capped 二分循环内 truncateText 换成 text_utils.writeHeadTailBounded（.down），保头尾+原 marker，二分预算语义不变。净 -2 行。红测「no-store capped tool result keeps head and tail」先红后绿；存量「large tool results stay valid」等 tool result 测试全绿（窄跑 exit 0）。全量 zig build test 本机多次被 shell 超时截断未取得完整 exit code，CI Linux 全量为权威门。
