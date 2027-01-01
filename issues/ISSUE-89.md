# ISSUE-89: /skills show 后菜单不关闭（tui-performance 3 条预存失败）

状态: open（P3 备案，用户拍板「先立案记着不阻塞」2027-01-01）

## 现象

`tests/e2e/tui-performance.test.ts` 三条测试单跑也挂（非并行负载 flake）：

- :438 overlapping skill commands keep the latest action and the shell alive
- :521 skills refresh discovers SKILL.md added inside an existing candidate directory
- :570 skills refresh preserves the canonical catalog for a symlinked HOME

症状一致：`/skills show` 后 skills 菜单停在打开态，后续 waitForPane 超时（31s）。

## 归因证据

- 在基线 worktree（ca46010097，波① src 删除之前）用基线二进制+基线测试原样复现：
  overlapping 61s 超时 EXIT=1；refresh 两条 2 fail EXIT=1。
- 判定为预存产品缺陷，与波① 审批 UI 删除无关（波① 收口报告已披露）。

## 线索（未核）

- `/skills show` 分支在 app_commands.zig:1006/:1096 附近，走 openMenuWithQuery；
  show 语义应展示后关菜单，疑似菜单关闭臂缺失或被 codemode-only 默认化改动影响。
- 修复时先写红测（菜单在 show 后应关闭），再修 src，真机 tmux 验证。

## 验收

三条测试单跑与整文件全绿；真机 `/skills show` 后菜单关闭、shell 正常。
