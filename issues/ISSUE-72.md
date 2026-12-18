# ISSUE-72: conductor 技能环境闸门误判——rex 1.0.1 不再注入 REX_SESSION

状态: open（根因已定位，修法就绪待实现；本轮按用户指令未开团）
优先级: P1（conductor 编排全被此闸门卡死：ISSUE-68 搬运两次因此降级为单 agent 直做）
来源: 2026-12-18 ISSUE-68 conductor 开团尝试；用户指令「如果不能开团先别开，把问题 conductor 暴露下先」
关联: ISSUE-68（被阻塞的任务）、ISSUE-67（上次同闸门降级直做的先例）

## 问题

conductor 技能（~/.claude/skills/conductor，实际落盘 /Users/admin/noxus/skills/conductor）的前置检查是 `test -n "${REX_SESSION:-}"`（SKILL.md description「Requires 跑在 rex 终端里（$REX_SESSION 已注入）」+ mechanics.md §0）。本机 rex 1.0.1 环境下该变量恒为空，闸门永远不过，conductor 无法开团——但实际上人就坐在 rex 终端里，rex CLI 完全可用。

## 根因（证据锚点，2026-12-18 实测）

1. **rex 1.0.1 只注入 REX_BLOCK，不注入 REX_SESSION**。实测 env：REX_BIN_DIR、REX_BLOCK、REX_SERVER 三个存在，REX_SESSION 缺席；经 `/bin/zsh -l -c env` 登录 shell 复核同样缺席（排除 fx 子进程剥变量的可能——fx 源码 grep REX_ 零命中，command_environment.zig 无过滤逻辑）。
2. **rex 官方 skill 文档已改口径**：`rex skill show` 明说「Rex sets REX_BLOCK when it opens a terminal」，且「a pane's full ID also names the session that holds it」——寻址权威从 REX_SESSION 换成了 REX_BLOCK。
3. **session 可由 REX_BLOCK 推导**：`rex window ls --json`（不带 -s，默认用 $REX_BLOCK 所在 session）返回 .session_id = session:01a286be-...（agent session，即本 fx 所在），实测验证通过。
4. rex version: 1.0.1，commit fd6318a2a，built 2026-12-03。conductor 技能写作时依赖的 REX_SESSION 注入行为在此版本已不存在（或从未在此安装形态存在）。

## 影响面（技能文本里所有 REX_SESSION 引用都要改）

- SKILL.md：description 的 Requires 句、Scope & Naming「团队 = conductor 自己的 rex session（$REX_SESSION）」。
- mechanics.md §0：前置检查 `test -n "${REX_SESSION:-}"`、「conductor 的地址 = 自己的 $REX_SESSION + $REX_BLOCK 全 ID」。
- mechanics.md §1：`S="$REX_SESSION"`、圈团队 `rex window ls -s "$S"`。
- mechanics.md §3 spawn 命令块：`rex window new -s "$REX_SESSION"`。
- mechanics.md §4/§5/§7：process/capture/close 各命令的 -s "$REX_SESSION"。
- 回报命令（§6）本身写死全 ID 不受影响，但生成契约时取 conductor session 的来源要换。

## 修法（最小改动）

1. mechanics.md §0 前置检查改为：`test -n "${REX_BLOCK:-}"`，随后 `S=$(rex window ls --json | python3 -c 'import json,sys;print(json.load(sys.stdin)["session_id"])')` 推导 session 全 ID；推导失败（rex 不可用/不在 rex 终端）才是真闸门不过。
2. 其余 REX_SESSION 引用统一替换为推导出的 $S（或直接用 rex 默认 session 行为省掉 -s）；SKILL.md Requires 句改为「Requires 跑在 rex 终端里（$REX_BLOCK 已注入）」。
3. 兼容旧版：若 REX_SESSION 存在则优先用它，缺失才走 REX_BLOCK 推导（一行 fallback，不引新依赖）。
4. 技能文件在 noxus 仓库（/Users/admin/noxus/skills/conductor），修改落在那边，不进本仓。

## 验收

- 在本机 rex 终端里 `test -n "${REX_BLOCK:-}"` 过、推导出的 session_id 与 `rex session list` 中本终端所在 session 一致。
- 按新 §0/§3 干跑一次 spawn 命令块（建 worktree + rex window new + process 校验 pi 前台），worker tab 出现在正确 session。
- conductor 完整跑通一轮 ISSUE-68 派发（impl + review 三签），不再因环境闸门降级。

## 备注

- 本轮 ISSUE-68 的红测准备已开头（上游 rule_updates.zig 168 行已取到 /tmp/t68_rule_updates.zig，模块/测试拆分方案已核：106 行模块 + 61 行测试），未落任何文件进仓库，worktree 干净。
- 上次 ISSUE-67 同闸门降级直做时把「$REX_SESSION 为空」当成了「不在 rex 终端」，判断错了——人在 rex 里，是变量名换了。本 issue 修正该结论。
