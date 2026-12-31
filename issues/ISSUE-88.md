# ISSUE-88 — 清掉 19 条基线预存单测失败（stale 波）

- **状态**: open（T-88 轮待派发）
- **立案**: 2026-12-31
- **用户拍板**: 「P4 先别动，把那 19 条基线预存 fail 按 stale 波派一轮清掉。」

## 清单（T-87 双全量对照确认，基线与 HEAD 逐条一致）

单测 19 条（zig build test 全量）：
1. core.app.app_callbacks cooperative speed
2. core.config.configured_provider invalid schemas
3. settings_catalog 15vs13
4. settings_keys ×3
5. session.history_snapshot
6. session_commands handlePermissions .auto vs .yolo（conductor 已亲测复现：expected .auto found .yolo，33/34）
7. tool_dispatch ×4（含 1 leak）
8. web_search_runtime ×3
9. tools.web.fetch ×2
10. ui.footer.input_presentation ×2（顺序相关）

另 E2E sessions.test.ts 5 条基线 fail（同环境基线复跑确认）：sent_rules 断言未随 ISSUE-68 更新、shell result resume 展开、hosted terminal crash、killed while tool runs、fault grid crashed-mid-tool/app-last。

## 归因预判（worker 须逐条核实，不许照单全收）

多数疑似 permission 移除波（060816493a 行为改 full-access）与 fast 波、ISSUE-68 语义变更后的过时断言——照 stale 波先例：**测试对齐产品现行为，产品代码零改动**；若核实出真产品 bug，停下写 expansion-request 回报，不许顺手改产品。

## 环境注意

- 全量在本机 command_runner 段慢（环境性），tmux 里跑；command_runner 4 条计时 flake 焦点复跑绿即归因环境，不算账
- E2E 用 env -u FX_HOME + FX_E2E_DISABLE_DOTENV=1 + FX_SOUND=0；tmux 全局 FX_HOME 已 unset
- history_snapshot 可能是 InvalidCache 顺序污染（O249 未根因），单独跑绿则查污染源，修不动如实备案

## 验收

- 19 条单测逐条转绿（或如实备案不可修原因）；sessions.test.ts 5 条同理
- 全量相对基线零新增失败；断言只许对齐现行为不许弱化保护（ISSUE-65 护栏、红测、TLA 驱动零触碰）
- fmt/surface 0；真机 --version + 一轮对话
