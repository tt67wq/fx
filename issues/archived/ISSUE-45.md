# ISSUE-45 — /compact 忙时被直接丢弃，无法排队

- 状态: closed（won't fix，用户取消实现）
- 优先级: P2（体验改进，非正确性缺陷）
- 来源: 用户会话观察 + conductor 定点调查（2026-12-05）

## 现象

模型回合运行中敲 `/compact`，提交层直接报 busy（"Wait for the active work to finish before compacting context."，activity_status.zig:61），意图被丢弃。用户必须等回合结束后手动再敲一次。

## 已核实事实（行号基于 main c881eacf6）

1. 三道忙闸门检查同一件事：input_submit_runtime.zig:85（submission.pending / isProcessing / queuedPromptCount / compactionStatus）、main.zig:1738（isProcessing / queuedPromptCount → false）、worker_runtime.zig:1226（worker_processing / queued_prompts / 槽位占用 → error.WorkerBusy）。
2. worker 队列机制已全套现成：槽位 queued_context_compaction（worker_runtime.zig:592，容量 1）、.queued 状态（:1248）、回合结束自动取活且压缩优先于排队提示词（takeNextWorkLocked :1848）、Esc 取消排队压缩（cancelContextCompaction :1252，单测 :3450）、会话切换清理（:2252，单测 :3410）。
3. 重复 /compact 幂等已实现：request_context_compaction 开头 compaction_pending 直接 return（input_submit_runtime.zig:77）。
4. 关键约束：enqueueContextCompaction（main.zig:1737）入队时即复制整份历史快照（snapshotHistory :1757）+ 凭据。忙时入队会拿到旧快照，漏掉正在跑的回合内容。
5. auth 凭据检查目前在入队前（admit_context_compaction，input_submit_runtime.zig:112）。

## 候选方向（待讨论轮论证）

- 方案 1（延迟建任务）：忙时只存「想压缩」标记，回合结束钩子里再拍快照、查凭据、入队。快照永远新鲜。
- 方案 2（忙时入队旧快照 + 执行前刷新）：worker 加刷新回调，跨层更多。
- 方案 3（不做）：评估 busy 提示是否已足够，改动收益比。

## 待拍板口径

- 排队的压缩先于下一个排队提示词执行（现有取活顺序），是否符合用户预期。
- worker 停止 / 会话切换时排队意图的清理归属。

## 讨论轮

T-45-discuss-a（正方：论证方案 1 可实现设计）/ T-45-discuss-b（反方：质疑必要性与时序风险）。产物与裁决见 .agents/tasks/（不入库）。

## 用户裁决（2026-12-07）：先拍板实现，后取消

conductor 初裁 won't fix 被用户推翻，理由成立：真实伤害不是「省一次重敲」，而是**遗忘成本**——忙时不能排队，回合结束后忘记压缩，下次想对话时才发现上下文占用高，被迫在交互时间点等待压缩。排队机制在意图产生的当下捕获意图，nudge（只提醒不承接）替代不了。日志零痕迹不构成否决：日志格式无拒绝事件 kind，且用户为直接证言。

实现口径（按裁决书合成）：
- 方案 1 延迟建任务：忙时存 worker 意图字段，finishProcessing 解锁后发事件，主线程走现有快照+认证+入队。
- 物化仅在 worker 空闲且提示词队列为空（提示词优先，避开 queued_history 陈旧坑）；takeNextWorkLocked 硬优先不动。
- 新增 Phase.queued，footer 显示「Compaction queued」。
- 意图不持久化（resume 后丢失，显式口径）；cooperative host 同路径覆盖（finishProcessing 公共收口）。
- 清理点 5 处：clearQueuedPromptsLocked / Esc / requestStop / finalization failure / 物化成功。


## 归档（2026-12-07）

用户最终决定不做（"算了，我不想做了"）。实现轮中止：fx-pi1 已在 worktree 分支产出红测 commit 248d35e8c + 实现 commit 53514762e（6 文件 +367/-11，未 push、未合 main），随分支删除一并丢弃；main 无任何产品代码改动，无需回滚。worker tab 已先行消失（疑似 fx 会话崩溃连带，MEMORY 2026-11-27 已知模式），worktree 与分支已回收。

讨论产物保留本地供重开参考：.agents/tasks/T-45-discuss-a/proposal.md、T-45-discuss-b/proposal.md、T-45-ruling.md（含合成技术方案与用户遗忘成本论据）。重开条件不变：真实用户 busy 拒绝频率数据（可先加 3 行计数日志）或伤害大于「一次重敲+遗忘成本」的变体场景。
