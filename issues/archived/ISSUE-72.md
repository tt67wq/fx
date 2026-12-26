# ISSUE-72: Lua 沙箱替代 QuickJS 的可行性立项（数据已验证，实施待拍板）

状态: closed（路线 C 已完成：QuickJS 已删除，Lua 为唯一 codemode 引擎，已合入并推双远端）
优先级: P3（瘦身候选，非缺陷；现状零风险零成本）
来源: 2026-12-22 quickjs-oxide 阅读引出的沙箱选型讨论 + 三轮 A/B 实测（216 次 async 链试验）
关联: ISSUE-65（codemode 嵌套失败护栏，桥面重写需保留）；vendor/quickjs（build.zig:471）

## 动机

codemode 现用 quickjs-ng（C，vendor 70,624 行，二进制含 988 个 JS 符号）。QuickJS 的语言面（ES2020+async）远超 codemode 实际需要；唯一不可削的是 async 工具链契约（host.zig:281 JS_EVAL_FLAG_ASYNC）。Lua 沙箱的卖点：工具调用同步化后，host.zig 的 promise drain/宽限（:34 drain_grace_ms、:296 起 drain 循环）可整体删除，宿主复杂度大降；LuaJIT/Lua 5.1 嵌入体积远小于 QuickJS。

## A/B 实测证据（三轮，数据在 /tmp/ab_lang/，报告页见下）

契约对等设计：Lua 版给同步 tools.call（阻塞返回表），JS 版给 await tools.call——这是「换 Lua」的真实形态，不是语法直译。

1. 简单脚本轮（96 次，qwen4-max）：JS 48/48，Lua 47/48。唯一失败是键大小写语义错，非语言坑。
2. async 链轮（48 次，8 个多步工具链任务）：JS 24/24，Lua 22/24。Lua 零语法错、零运行错、零 async 惯性错（正则扫全部脚本核实）。
3. 交叉轮（a3 修题 + 长脚本 L1–L4 + 四模型，216 次总量）：Lua 105/108 = 97.2% 反超 JS 100/108 = 92.6%。

| 模型 | JS | Lua |
|------|-----|-----|
| qwen4-max | 36/36 | 35/36 |
| MiniMax-M4 | 23/24 | 24/24 |
| deepseek-flash | 18/24 | 22/24 |
| k3.2-flash | 23/24 | 24/24 |

失败解剖：Lua 3 败全是 API 契约理解错（没取 .content / 幻觉全局函数），JS 同样犯（deepseek 6 个 JS 失败即此类）；JS 另有 const 重赋值、作用域错各 1。担心的 1-based、~=、冒号方法调用、async 惯性：216 样本零出现。长脚本子集 JS 33/36、Lua 34/36，长度未放大 Lua 劣势。

假说（未证）：同步契约让模型只管语言一件事；JS 要同时管语言和 async，出错面更大。

## 剩余成本（纯工程，非模型）

- src/tools/codemode/ 全目录 8,329 行 Zig（host/bridge/bindings/sandbox/catalog/discovery/store/shell + 194 个内嵌测试）按 Lua C API 重写或适配
- 提示词/工具文档从 JS 改 Lua（tools.zig codemode 描述、skill 文档）
- JSON 编解码依赖：Lua 无内置 JSON，需 cjson 或手写 shim（实验用 ~80 行 shim 已验证可行）
- ISSUE-65 失败护栏的桥面接线（recordNestedCall streak identity）需在新桥重落
- tests/e2e codemode 相关 e2e + PGSO corpus 分类复核

## 重开条件（满足其一进讨论轮）

1. ~~二进制体积压力~~（2026-12-22 用户确认本分叉无体积压力，此条作废；上游 PGSO 上限不适用该分叉）
2. 用户明确拍板投入瘦身
3. QuickJS 维护/安全事件（CVE、上游停滞）使替换收益上升
4. 新证据推翻本轮结论（如真实 codemode 长会话中 Lua 出错率显著高于 JS）

选型已定（见下），实施仍等用户明确开工指令。

## 未测边界（讨论轮需补）

正则重度脚本、>100 行超长脚本、真实 codemode 会话回放（非合成任务）、LuaJIT vs PUC Lua 5.4 选型、沙箱逃逸面对比（QuickJS 无 OS 访问 vs Lua 需手动裁剪 io/os/debug 库）。

## 实验资产

- harness: /tmp/ab_lang/async_harness.py（断点续跑，python3 async_harness.py <trials> <model> <tag>）
- 数据: /tmp/ab_lang/async_results_*.json（含全部脚本原文）+ tally.py 汇总
- 报告页: ~/.answer-me-with-html/pages/ab-lua-vs-js.html、ab-async-chain.html、ab-cross-model.html
- 注意: /tmp 资产易失，重开时若已清理需按报告页口径重建


## 选型决定（2026-12-22 用户拍板）

选 PUC Lua 5.4（官方参考实现）。理由：维护最稳、C 源码 ~30 个文件直接进 zig build（与 vendor/quickjs 同构）、语义干净（整数除法/utf8/<close>）。LuaJIT 留作解释速度不足时的备选。

注意：三轮 A/B 数据（216 样本）在 LuaJIT 2.1（5.1 语义）上取得；5.4 回归已于 2026-12-22 补完（96 次 96.9%，见下），结论不变。沙箱裁剪清单：io/os/debug/package 不注册，loadstring env 隔离，JSON 用手写 shim（实验 ~80 行版已验证）。


## 5.4 回归结果（2026-12-22，选型后补测）

PUC Lua 5.4.8（GitHub lua/lua v5.4.8 源码本地编译，lua.org 下载被 405 挡）跑同一套 12 任务 × 4 模型 × 2 次 = 96 次：**93/96 = 96.9%**，与 LuaJIT 轮的 97.2% 持平。

| 模型 | Lua 5.4 |
|------|---------|
| qwen4-max | 24/24 |
| MiniMax-M4 | 24/24 |
| deepseek-flash | 21/24 |
| k3.2-flash | 24/24 |

3 个失败全在 deepseek，且全是老毛病非 5.4 语义坑：1 次模型拒答输出散文（syntax）、1 次多返回 steps 字段（semantic）、1 次幻觉 tools.read_file（runtime，与 LuaJIT 轮同款）。5.4 特有语义（整数除法/utf8/<close>）零踩坑。结论：选型回归通过，LuaJIT→5.4 结论不变。

实验资产：/tmp/lua54-src/lua54（二进制）、async_results_lua54*.json 四份。harness 已切 5.4 并支持 lua-only 模式（第 4 参）。

## Phase A landing record (2026-12-22)

- Merged to main: 1dce3543c3 (ff from red baseline 6b74ab2971). Chain: 944e8f90b1 impl -> 6789cfe697 fix round 1 (8 findings) -> 07626b531c fix a3 (host-owned conv arena + shared budget + console errdefer + atpanic removal) -> 1dce3543c3 a3b (stable FailingAllocator sweep).
- Three signs: 29/29 tests green fresh-cache (12 contract byte-identical + 17 regression); conductor verified every round personally (anchors + fresh-cache runs + flake root cause luai_makeseed time/ASLR vs checkAllAllocationFailures); independent review pass sha=1dce3543c3 (review commit dc32a70c2d, probes: leak live=0 both directions, conversion MemoryLimit/Timeout/Cancelled bounded, 254-point sweep leaks=0).
- Review loop: 3 rounds (cap 2 exceeded, conductor arbitration recorded in .agents/tasks/T-72-round/manifest.json).
- Security posture: safe libs only, text-only chunks, instruction hook + sticky escalation defeats pcall/coroutine budget escape, conversion shares MemBudget and checks deadline/cancel every 64 nodes, no local arena across raising Lua calls.
- Phase A scope: lua_host.zig standalone (not yet wired into codemode tool). Real-binary end-to-end gate belongs to Phase B (bridge/tool wiring + tools.list/searchTools/describeTool/text globals + e2e + corpus registration). Not claimed ready as a user feature yet.

## Phase B landing record (2026-12-23)

路线 C（用户拍板）：Lua 默认引擎、QuickJS 降可选、观察后才删。Phase B 把 Phase A 的独立 lua_host 接进 codemode 工具面。

- 实现: impl-b 0b02a1701c（discovery 面 tools.list/searchTools/describeTool/text + SandboxFor 泛型 + experimental.codemode_engine 配置键，profile-only）+ impl-c 895d0a3682（runOnEngine 单执行路径、App/Ask 引擎访问器、双引擎工具描述）。
- 评审: review-d 第 1 轮 changes-requested（B1 discovery 回调漏 deadline/cancel 检查、B2 schema 解析 OOM 误报 invalid-JSON、B3 SandboxFor.cancelRequested 写死 JS 别名致 Lua 实例化编译不过）；fix 04997f44d5 红先行修复 + 6 条 append-only 回归测试；第 2 轮 pass（三探针复跑 + 泛型全方法 Lua 实例化编译探针 + 回归测试真红能力审计）。
- conductor 合并波: 27f5225c59 合入 main；9dd21671cb 统一双 CodemodeEngine 枚举（tooling 别名 config）+ 清死代码 fallback + engine gate 随 bootstrap 重置；7aba64b00c 新增 tests/e2e/codemode-engine.test.ts（verify-codemode-engine，corpus + shard weight 注册，ci-shards 11/11）。
- 验收: fresh-cache codemode 584/589（5 skip）+ lua 86/86 + sandbox 41/41，四边界脚本 + fmt 全 0；真机双引擎驱动（隔离 HOME + fake gateway + 主 checkout 二进制）：lua 同步 tools.call 读文件 EXIT=0、js await 路径 EXIT=0，stderr 仅 Running script 提示行。
- 配置口径: experimental.codemode_engine 为 files-only 键（与 experimental 全家一致，fx config set 拒绝并提示编辑 settings.json）；默认 js，行为零变化。
- 已知非阻塞: cancel-flag 回归测试断言可观测契约但不钉新入口检查（eval 尾检查兜底）；QuickJS 安全面另见 quickjs-security 报告（vendor 0.18.0 含上游未修缺陷，加速路线 C 的论据）。

下一步（路线 C 剩余）: 用户真实使用观察期 → JS async 并发使用频率统计 → 默认切 lua + QuickJS 降 opt-in → 观察后才删。


## 最终落地记录：删除 QuickJS，all-in Lua（2026-12-26）

- 决策与实现：用户观察期后拍板删除 QuickJS。主干删除 commit `d9ef09471f` 移除 `vendor/quickjs/`、`build.zig` 的 `addQuickJs` 链接、`src/tools/codemode/host.zig` 及纯 JS 测试/fuzz（净删约 8.66 万行）。`CodemodeEngine` 收敛为 `enum { lua }`，默认 `lua`，显式 `js` 在 `parseSettingsJson` 拒绝（`InvalidProfileConfiguration`）。
- 模型描述与文档：`codemode_description` 从遗留 JS 顶层描述改为准确的 Lua 5.4 描述（984 字节 ≤1024 上限）；README Codemode 节、`settings_keys` 描述、`THIRD_PARTY_NOTICES.md` 同步更新。
- E2E 迁移：4 个通用行为 E2E（admission/cancel/failure-streak/output）迁到显式 Lua 引擎与 Lua 脚本，用例数 33/2/3/5 不减；`codemode-engine.test.ts` 改为测显式 lua、默认 lua、拒绝 js 三契约；PGSO corpus 与 shard 权重条目不变。
- 三签：测试报告 PASS；conductor 亲核断言与 diff 并亲跑窄单测（codemode 223、lua 102 等 13 个模块全绿）与 E2E；独立评审 worker 给出 `approve`，`REVIEWED_SHA=b9e86aec42cd412d231a62447dded2e1cba357d1`（评审 SHA 后仅跟了一个改注释与测试变量名的纯清理小 commit，不改产品行为）。评审亲跑 5 个 E2E 全 46/46 绿，对抗探针确认无拒绝类断言假绿、无配置放行旁路，resume 不依赖 `codemode_engine`。
- 后续非阻塞小修：Lua 报错信息两处 parity 小缺口（unknown tool 相近建议、InvalidToolArguments 字段详情）已单独立 ISSUE-78。
