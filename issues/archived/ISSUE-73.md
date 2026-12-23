# ISSUE-73: Lua codemode 嵌套 tools.call 返回 nil（真机会话路径）+ engine 切换重启不生效

- 状态: closed（d269ee00eb 修复，conductor 独立复核通过：26/26 lua host 测试、27/27 描述测试、双引擎 e2e 2/2、真机多步脚本 table/string/n=11 全对；P3 干净环境不可复现，现 settings=lua 与会话行为一致，无残留异常）
- 优先级: P1（Lua 沙盒多步脚本在真机会话里基本不可用；route C 观察期被阻塞）
- 关联: ISSUE-72（Lua 沙盒 Phase A/B 已合入 main e0653a0866，三签 + 双引擎 e2e 全绿）
- 发现方式: conductor 真机会话实测（engine=lua），非测试环境

## 一、现象（三个关联问题）

### P1 嵌套 tools.call 宿主执行成功，但脚本拿到 nil
- 脚本里 local r = tools.call("run_command", {...}) 之后 type(r) == "nil"。
- 宿主侧嵌套调用真实执行且 ok：失败 dump 里 "Last nested output before failure (run_command, ok, ...ms)" 带完整 output_delta JSON（exit_code、full_output_handle 都在）。
- run_command / read_file / grep_files 全部中招（约 200 次探针一致复现）。
- 对照组正常：tools.list() 返回 11 个工具名；searchTools / describeTool 返回值正常；print 正常。
- 注意 text() 成功时返回 nil 是设计内（textCallback return 0），不是本 bug 的一部分。

### P2 "sync" 来源不明（根因第一线索）
- 工具描述 src/builtins/tools.zig:803 教模型写 sync tools.call(name, {args})。
- 但全 src/ 与 vendor/ 没有任何 sync 全局定义（grep -w 核实，installGlobalsCallback 只注册 print/text/store/load/searchTools/describeTool/console/tools{call,list}）。
- 诡异的是 sync tools.call(...) 在脚本顶层能跑通（嵌套工具真的执行、不报 attempt to call a nil value），放进函数体/if 块里却报 syntax error near 'tools'。
- 两种解释待核：①存在未被找到的脚本预处理改写（strip sync 之类）；②运行二进制与 checkout 不一致。修复 agent 请先核这条。

### P3 engine 切回 js 重启后不生效
- ~/.fx/settings.json 顶层 experimental.codemode_engine = "js"，fx config get 确认 js。
- 无 workspace 覆盖（workspaces 空）、.fx.json 无该键、profile codemode-only 的 profile.json 只有 tools:["codemode"]。
- 用户重启 fx（新 PID、zig-out/bin/fx，mtime Dec 23 10:27）后，会话仍按 Lua 解析：JS 的 // 注释报 "[string \"codemode.lua\"]:1: unexpected symbol near '//'"。
- 相关代码：main.zig:1959 codemodeEngine() 从 loadMergedSettings 读并缓存 codemode_engine_gate；main.zig:1975 reresolveCodemodeGateAfterBootstrap 只在 codemode_gate_from_cwd 时重置。
- 嫌疑：resume 路径钉住 engine / 其他配置层覆盖 / settings 启动时被外部改写（magpie 有整文件重写前科，settings.json mtime 与重启同分钟）。

## 二、最小复现

engine=lua 的真机会话，codemode 脚本：

    local r = tools.call("read_file", { path = "<已知存在的文件>" })
    error("TYPE=" .. type(r))

预期失败 dump：嵌套 read_file ok（有内容），但 TYPE=nil。
对照：local lst = tools.list(); error("N=" .. #lst) 正常返回 11。

关键反差：e2e tests/e2e/codemode-engine.test.ts "the lua engine runs a sync tools.call script end to end" 用裸 tools.call + text(r) 是通过的。单测/e2e 路径正常、真机会话路径 nil，说明差异在真机 wrapper/backend 链，不在 lua_host 纯逻辑。

## 三、已核锚点（conductor 亲读）

- toolsCallCallback src/tools/codemode/lua_host.zig:713-772：cancel/deadline 检查 → bindings.findIn 白名单 → luaToJsonTop + jsonStringifyAlloc → backend.call → arena.dupe 搬运 → parseFromSliceLeaky → jsonValueToLua → return 1；非 JSON 响应 lua_pushlstring return 1。源码看起来正确。
- installGlobalsCallback lua_host.zig:525-568：注册面见 P2，无 sync。
- eval 路径 lua_host.zig:276-313：lua_pcallk(install) → luaL_loadbufferx → lua_pcallk(0,1) → renderResultCallback。
- backend 链：codemode_tool.zig:356 setToolBackend(bridge.backend(state))；bridge.zig backend() :38、call() :71、shellResult :739-790、isShellBackedFaceName :1532、registeredName :1535（run_command→shell）。
- textCallback lua_host.zig:777 附近：complete 时 return 0（设计内）。

## 四、待查假设（按怀疑度排序）

1. H1（P2 连带 P1）：先核二进制新鲜度 —— zig-out/bin/fx 是否等于 main e0653a0866 的构建；再查 sync 语法为何可执行（脚本预处理搜索建议限定 codemode_tool.zig / tool_runtime.zig 的 script 改写点，勿全库无限 grep）。
2. H2：真机路径 backend.call 内部重入同一 lua_State 或事件循环，回调 return 1 前栈被清；或 conv_arena / checkConversionBudget 在真机配置下提前重置。
3. H3：真机嵌套走 bridge shellResult 等 wrapper 与 e2e 直连不同，返回值在 wrapper 丢失。e2e 绿真机红，优先 diff 这两条路径。
4. H4（P3）：engine gate 缓存与 resume 恢复顺序；或 settings 被 magpie 启动时重写。建议 FX_TRACE 打印 merged settings 实际值定位，不要猜。

## 五、调查期 workaround

脚本末尾加 error("SHOW")：失败 dump 的 "Last nested output before failure" 携带 output_delta JSON，是当前唯一能读到嵌套结果的通道。仅 workaround，不是修复。

## 六、验收门

1. 红测先行：构造还原真机会话路径的回归用例（现有 e2e 是绿的，需新用例覆盖真机 wrapper 链）。
2. 真机 ./zig-out/bin/fx engine=lua：local r = tools.call("read_file", ...); text(type(r)) 输出 table；run_command / grep_files 同理。
3. engine js/lua 切换重启即生效（P3），双引擎 e2e 保持绿。
4. builtins/tools.zig:803 描述与实际语法对齐（sync 若不存在则从描述删除，避免继续教模型写非法语法）。
5. zig fmt、边界脚本、CI 精确 commit 全绿；真机驱动至少一条多步脚本端到端。

## 七、环境备忘

- main e0653a0866；profile codemode-only（~/.fx/agents/codemode-only/profile.json）。
- 切 js 前的 settings 备份：/tmp/fx_settings_backup_js_switchback.json。
- 教训：本 issue 的调查在真机上烧了约 200 次重复探针（conductor 循环缺陷）。修复 agent 请按 H1→H3 顺序定点核查，每步拿到新证据再走下一步，勿重复同参 grep。

## 八、根因与修复（修复 agent 回填）

**P1 + P2 是同一个根因，且不在 lua_host / bridge / backend，而在模型-facing 工具描述。**

- `sync` 既不是 Lua 关键字也不是已注册全局（vendor/lua 是标准 PUC Lua 5.4，installGlobalsCallback 无 sync）。描述 `src/builtins/tools.zig:803` 却教模型写 `sync tools.call(name, {args})`。
- 模型照抄成 `local r = sync tools.call(...)` 时，Lua 把它解析成两条语句：`local r = sync`（sync 是未定义全局 → r = nil）+ 紧跟的 `tools.call(...)`（真实执行、结果被丢弃）。这就是「宿主执行 ok、脚本拿到 nil」的全部真相。
- 写成裸语句 `sync tools.call(...)` 则报 syntax error near 'tools'。issue 里「顶层能跑、函数体语法错」是把这两种形态记反了。
- 实证（fake gateway + 真二进制，fx ask 路径即可复现，无需真机 TUI）：
  - `local r = sync tools.call("read_file", ...)` → 嵌套 ok，`type(r)=nil`；先 `sync=42` 再写同句 → `r=42`，坐实解析拆分。
  - 裸 `local r = tools.call("run_command", ...)` → `type(r)=table`、exit=0；read_file/grep_files 返回 string（非 JSON 文本走 raw string 分支），均非 nil。
- 修复：描述去掉 `sync`，改为 `Lua: call fx tools with tools.call(name, {args})`。新增两条回归：描述不得再含 `sync tools.call`（tools.zig 描述测试）；lua_host_tests 钉住 sync 前缀绑定的是未定义全局而非调用结果。
- 验收：zig build 通过；`zig build test -Dtest-filter=codemode` 绿；双引擎 e2e codemode-engine.test.ts 绿；zig fmt --check 与 check-public-surface.sh 通过；新二进制真机驱动多步脚本（run_command+read_file+tools.list）端到端通过。

**P3（切 js 重启不生效）在干净 settings 下不可复现。** 新进程 + 全局 js settings 实测走 JS（`//` 注释被当 JS 接受）；engine gate 每进程从 merged settings 新读，session prefs 不存 engine，无 resume 钉住。怀疑仍是 magpie 启动时整文件重写 settings（有前科），或 conductor 在旧进程/旧缓存里验证。需在 conductor 活环境用 FX_TRACE 打印 merged settings 实际值定位，本次未改 engine gate 代码（无可复现证据，不臆造修复）。

## 九、后续小修（2026-12-23 会话体检发现）

12-23 全天 Lua 会话体检（排除 conductor 探针）：修复后干净会话 206 成功/22 失败，全新会话 48/50。其中 15 次失败源于第八节备案的 "returning the parsed result table" 措辞——run_command 返回 table 而 read_file/grep_files 返回 string，模型对 table 用 r:sub()、对 string 取 .output_delta、找不存在的 JSON 库。

38a278b8bd 把该句改为按工具说明返回形态：JSON results become tables (run_command: .output/.exit_code), plain text stays a string (read_file, grep_files)。红测先行（3 条新断言：禁旧句 + 钉两个新短语），描述测试 33/33、lua host 57/57、双引擎 e2e 2/2，script 描述 440 字节 < 1024 帽。

其余体检发现不修代码：旧会话历史污染（旧描述+SHOW 习惯照抄，compact 或自然消退）；跨引擎语法惯性每会话约 1 次且全部一步自愈。
