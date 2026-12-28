# ISSUE-80: 去掉启动登录引导（onboarding picker）

状态: open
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
