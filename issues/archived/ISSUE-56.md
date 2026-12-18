# ISSUE-56: magpie 重写 ~/.fx/settings.json 剥掉手工 metadata（外部问题记录）

状态: closed（2026-12-18 归档，外部问题跟踪转上游 #9896）
优先级: P3（个人 fork + 本地代理组合才会遇到；有手工恢复手段）
来源: 2026-12-11 开启 qwen4-max thinking 过程中两次配置被覆盖

## 问题

magpie 的 fx 适配层会整段重写 `~/.fx/settings.json` 中它管理的部分。用户手工加进 `providers.magpie.model_metadata` 的字段（如 `reasoning_efforts`）会在 magpie 下一次同步时被剥掉，因为 magpie 按自家模型库重建 metadata，库里没有该模型的思考档位。

观察到三次覆盖：

| 时间 | 现象 | 证据 |
| --- | --- | --- |
| 12-11 22:30:18 | 整文件损坏：providers 清空、models 变成 {"gateway":"effort"} | 损坏副本 /tmp/fx_settings_corrupted_2230.json |
| 12-11 22:42:48 | reasoning_efforts 被剥掉，其余键保留 | 无新备份产生 |
| 12-11 22:49:57 | magpie 日志明确记录写入 | app.log: "fx: disconnected from magpie, ~/.fx/settings.json written" |
| 12-12 02:53:04 | reasoning_efforts 再次被剥掉 | mtime 变化，字段消失 |

## 归因证据（magpie 侧）

- magpie 二进制含 fx 适配层：internal/fx/fx.go、internal/agent/fx.go；`magpie agents` 列出 fx → ~/.fx/settings.json
- 字符串表含 fx 的 metadata 键名：model_metadata、reasoning_efforts、supports_tool_use、context_window
- 提示语「.fx reads its settings at start-up — restart open fx sessions to use this」证明它主动写该文件
- app.log 22:49:57 有直接写入记录（disconnect 路径）
- 覆盖均无 fx 式备份（fx 的 settings_store 每次写入前留备份），排除 fx 自身写入路径

22:30 整文件损坏的确切触发行未钉死（闭源二进制，证据到函数名级）。

## fx 侧已核事实

- fx 正常写入路径 applyUserPatchToRoot（src/core/config/settings_store.zig:1260）只改已知键，保留 model_metadata 等未知键；写入前 createBackupBestEffort 留备份
- fx 读 settings 只在启动时；运行中实例不会感知外部修改，但也没有发现 fx 整文件回写旧内存快照的路径
- 手工把 reasoning_efforts 写回后真机验证通过：fx ask EXIT=0，session 回放含 reasoning_content（12-11 22:50 与 12-12 08:56 两次）

## 处置

- 根因在 magpie，不在本仓库。已上报：https://github.com/yetone/magpie/issues/9896（merge 而非 replace + models.dev 档位写入 + 版本门控对 fork 失效 + 22:30 整文件损坏另附）
- 本仓库可选防御（未立项）：检测到 model_metadata 被外部剥掉关键字段时给一次 notice；成本高收益低，暂不做
- 用户侧恢复手段：把 reasoning_efforts 写回 settings.json 即可；thinking 失效时先查该字段

## 关联

- ISSUE-55（thinking 展示）：重开条件①「主力模型产 reasoning」已实际触发
- qwen4-max thinking 开启记录：~/.answer-me-with-html/pages/qwen4-max-thinking-20261211-225106.html


## 归档（2026-12-18）

根因在 magpie 闭源二进制，本仓库无实现项，归档。上游 #9896 现状（2026-12-18 查）：仍 OPEN，维护者未回应，无正式 PR。贡献者 ggbdpq 给了个人分支 fix/9896-fx-model-metadata-merge + patch（根因 internal/agent/fx.go fxKept 整块重建 model_metadata，修法写入前按条目预合并保留未知键），但未开 PR 未合主线。providers:{} 整文件清空被定位为 Disconnect 设计行为（非同一 bug，不改）。

临时手段不变：thinking 失效时手动把 reasoning_efforts 写回 settings.json。彻底解决等上游合 PR。后续跟踪直接看上游 #9896，不再在本仓库立 issue。
