# ISSUE-88 — 清掉 19 条基线预存单测失败（stale 波）

- **状态**: closed（2027-01-01 三签合入；history_snapshot 备案另议）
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

## 落地记录（2027-01-01）

- impl b68b826042 合入 88c9cbfe6a（10 files +141/-136，5 commit，全 test 面）。
- 19 单测清 18 + 5 E2E 全清；6 leaks 随修复消亡；sessions.test.ts 64/64。
- history_snapshot 如实备案：单跑 18/18 绿、全量红（顺序污染 O249）；根因锚定 071fd5eb01 加 cache_read_tokens 未升 format_version/absentFromCaches，修它属产品代码另立任务（待用户拍板）。
- 独立评审 fx-fx2 pass（5e12ce32b0）：8 条归因抽查含 3 条安全语义反转全部证实为 permission 波有意行为；denyWebSearchPermission 确认 test-only；红绿亲验 3 条基线红→交付绿；保护面 diff 0。
- conductor 合并后亲验：build 0、handlePermissions/dispatchToolCall 宽扫绿、fmt 0、--version stderr 0、tmux 真机对话正常。
- 非阻断备注：①tmux-helpers DEFAULT_UNSET_ENV_KEYS 缺 FX_HOME（harness 缺口，可小修）②过窄 -Dtest-filter 惰性分析假绿风险，stale 波验收今后用宽 filter 并核对测试名在运行列表（评审方法学，记 MEMORY）。
