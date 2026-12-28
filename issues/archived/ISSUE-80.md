# ISSUE-80: 去掉启动登录引导（onboarding picker）

状态: closed（5303be9971 落地，合并见 main）
优先级: P3（fork 只用 magpie 自定义 provider，Vercel 登录/API key 引导对本 fork 无意义；误触发时挡住整个 TUI）
来源: 2026-12-28 用户实测——T-78 worker 隔离 HOME 配置摆错位置时掉进登录引导屏，用户拍板「这个登录引导对我也没用，立个issue后面去掉」

## 问题

无 active credential 且未跳过 onboarding 时，启动直接弹「Welcome to fx / Sign in with Vercel / Add an API key」选择屏，挡住 TUI。本 fork 唯一 provider 是 magpie（auth type none，base_url 本地代理），Vercel 登录与 API key 引导都用不上；配置缺失时更有用的是直接报错指出 settings 路径，而不是引导登录一个不用的服务。

## 已勘锚点

- 触发判定：`src/core/app/app_bootstrap_runtime.zig:403` `if (startup_auth_view.active_source == null and !startup_auth_view.onboarding_skipped)` → 开引导；:1196 有测试 "opens onboarding before first frame without a credential"。
- 打开点：`src/core/app/app_auth_runtime.zig:205/:476` `app.auth.openOnboardingPicker(app.alloc)`。
- 渲染：`src/ui/footer/picker_presentation.zig:377` "Welcome to fx"、:427 "Sign in with Vercel"、composeOnboardingPickerRow(:343) 及 :2043-2080 一组单测。
- 关联面：`/login` 命令与 `login_providers`（src/builtins/commands.zig:26）是否一并去掉需实施轮判断——用户只说引导屏没用，/login 手动命令去留待实施时给方案（倾向一起删，fork 无 Vercel 凭据路径）。

## 拟定方向（实施轮细化）

1. 删除启动引导判定与 openOnboardingPicker 调用：无凭据时直接进 TUI，状态行/notice 报「无可用 provider，检查 $FX_HOME/settings.json」（具体文案实施轮定），不挡屏。
2. 删除 onboarding picker 渲染段与对应单测；esc-skip 状态字段（onboarding_skipped/credential_onboarding_skipped）若只剩引导用途一并清。
3. /login 与 login_providers 去留给方案后一起裁。
4. 老 settings 里的 onboarding 相关键保持读容忍（沿 fast 波先例）。

## 验收口径

- 无凭据启动：不弹引导，TUI 可用，提示指向 settings 路径；真机验证（隔离空 FX_HOME）。
- 有 magpie 配置启动：行为不变。
- TDD 红测先行；相关单测/E2E（onboarding 相关测试删或改写）绿；fmt/边界脚本过。

## 范围约束

- 不动 provider 解析与凭据 inventory 本身（magpie auth none 路径必须不受影响）。
- 纯去除 + 提示替代，不新增配置键。

## 落地记录（2026-12-28）

- 实现走契约最小路径：无凭据启动直接进 TUI，writeMissingCredentialStartupNotice 报 settings 路径 + /provider（displayText 正确改写 $FX_HOME 语义）；Welcome 引导渲染、onboarding_skipped 状态面、esc-skip 分支全删。
- /login 斜杠 + fx login CLI 一并删（解析、流程、picker 目的地、FX_TEST_SKIP_ONBOARDING 测试钩子）；fx teams/logout 保留，文案改指 /provider。"Sign in with Vercel" 作为 oauth 设备码流程标题保留（/provider 手动路径仍用）。
- 71 files +290/-1228；越界部分全是 stale 测试/夹具/注册表对齐（沿 fast/MCP 波先例），报告逐条列明。
- 验收：红绿证据齐（bootstrap 单测红→绿、E2E 空 HOME 红→绿、/login 删除红→绿）；conductor 亲跑 bootstrap+auth_runtime 192/192、tui-startup 21 pass/3 skip/0 fail（35.8s）、main 合并后 build 0、真机空 FX_HOME tmux 三验（无 Welcome、composer 可输入、/login Unknown command）。
- worker 基线复跑归因一批既有失败（cli_surface 2、command_specs 1、picker_presentation 1、output_contracts 3、render 宽扫 12 fail+7 crash、若干宽 filter 编译错），全部基线同样失败，非本轮引入——这是下一笔 stale 尾账（含 fast 波漏改的 composer_deletion/orchestrator/recovery 测试调用点）。
- 静态门全过：fmt/public-surface/cli-shape/recovery+agents boundary/corpus/ci-shards 11/0。
