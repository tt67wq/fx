----------------------------- MODULE StepBoundary -----------------------------
(***************************************************************************)
(* The crossing timings at one step boundary of the orchestrator's step    *)
(* loop (src/core/agent/runtime/orchestrator.zig, processQueuedPromptLoop,  *)
(* agent_steps_loop at :7861): compaction x tool batch x cancel, and        *)
(* steering x the finalize boundary. ISSUE-86 P2; this model is the         *)
(* acceptance authority for the P3 stage split, which must move the code    *)
(* without changing any behavior it pins.                                   *)
(*                                                                         *)
(* One turn is a sequence of steps. Each step passes these phases:          *)
(*   boundary     the step-top boundary: the cancel flag check (:7881),     *)
(*                then steering with kind .model (:7910). Guidance drained  *)
(*                here rides this step's request. A handoff ends the turn   *)
(*                so the queued prompt runs as its own turn (:188).         *)
(*   preflight    build and measure the request; wants_compaction is        *)
(*                has_new_compactable_context and (overflow_pending or      *)
(*                size.due()) (:8413). The environment chooses the inputs;  *)
(*                a due decision runs compaction inside this step, before   *)
(*                the send, and a step that compacted does not compact      *)
(*                again: the fold leaves nothing new to compact.            *)
(*   compacting   compactContext (:7144) runs the summary call, which the   *)
(*                cancel flag can interrupt (compactor.zig :192, and the    *)
(*                re-check at orchestrator.zig :7190). A cancel observed    *)
(*                before the commit settles the turn as interrupted at the  *)
(*                catch (:8500). A cancel that lands during publication     *)
(*                after the commit does not unwind it: the successful       *)
(*                acknowledgement wins (:7200), the summary stays           *)
(*                installed, and the next step-top check stops the turn     *)
(*                without another send.                                     *)
(*   postcheck    after a successful compaction, steering is observed       *)
(*                again (:8603) so a message queued while compaction ran    *)
(*                rides the rebuilt request instead of waiting for the      *)
(*                reply after it; then continue re-enters the step top.     *)
(*   sending      the provider call. A cancel interrupts it; everything     *)
(*                earlier steps and batches appended stays in the suffix.   *)
(*   batch        the reply asked for tools. appendAssistantToolCallStep    *)
(*                (:10524) appends the assistant tool-call step, then the   *)
(*                leading parallel group runs (leadingParallelGroup,        *)
(*                runParallelCalls :10986, assembleParallelToolResults      *)
(*                :11030). Each settled result lands in the within-turn     *)
(*                suffix before the next call or group starts               *)
(*                (appendOrdinaryExecutedResult :12660, tool_batch.zig      *)
(*                :502), so a later compaction reads it as source. A cancel *)
(*                between calls stops the batch; the settled results stay   *)
(*                and the interrupted turn is persisted once (:11058,       *)
(*                :11061).                                                  *)
(*   finalize     the reply is a final answer. Steering with kind           *)
(*                .finalizing is observed before the terminal persist       *)
(*                (:12722, :12823, continue_steering_after_stop :332).      *)
(*                Guidance continues this turn; a handoff finishes the      *)
(*                turn normally and the queued prompt runs as the next      *)
(*                turn, never inside the finished one.                      *)
(*                                                                         *)
(* Abstractions, held fixed so the state space stays minute-scale:          *)
(*   - The step limit is 0 (unlimited, agent_steps.allowsStep);             *)
(*     EmptyReply.tla pins the limit itself. MaxSends and MaxSteps bound    *)
(*     the state space, not the product.                                    *)
(*   - Each step's reply is a batch of one or two tool calls, or a final    *)
(*     answer. Each settled result lands in the suffix on its own, in call  *)
(*     order, which covers a parallel group assembling in order. The        *)
(*     empty-reply nudge is EmptyReply.tla's subject.                       *)
(*   - Compaction folds the entries older than this step into one summary   *)
(*     entry and keeps this step's assistant step, results, and steering    *)
(*     after it, in order. The turn's result ledger is never renumbered.    *)
(*   - Steering messages carry unique ids. A drain takes the whole queue    *)
(*     once; a later boundary sees only what arrived after it.              *)
(*   - Arrivals (cancel, steering queue, handoff) are environment actions   *)
(*     that may interleave anywhere while the turn runs, with no fairness:  *)
(*     a turn that reaches its answer undisturbed is a real behavior. The   *)
(*     loop's own progress has weak fairness, so a requested cancel is      *)
(*     eventually observed.                                                 *)
(*                                                                         *)
(* Bug plants one defect; check.sh names the rule that must catch each.     *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS MaxSteps, MaxSends, MaxMsgs, Bug

Phases == {"boundary", "preflight", "compacting", "postcheck", "sending",
           "batch", "finalize", "done"}
Outcomes == {"none", "answered", "interrupted", "handoff"}

VARIABLES
    phase,        \* where the loop is
    step,         \* requests sent this turn
    batch_plan,   \* the calls this step's reply asked for, 1 or 2
    executed,     \* results settled in the current batch
    suffix,       \* within-turn suffix entries, in order
    compacted,    \* a compaction committed this turn
    steer_queue,  \* steering ids queued, not yet drained
    injected,     \* steering ids drained into the suffix, in drain order
    next_msg,     \* next fresh steering id
    handoff_q,    \* a queued prompt that cannot join this turn waits
    cancel,       \* the cancel flag
    outcome       \* how the turn ended

vars == <<phase, step, batch_plan, executed, suffix, compacted,
          steer_queue, injected, next_msg, handoff_q, cancel, outcome>>

-----------------------------------------------------------------------------
\* Suffix entries. "a" is the assistant tool-call step, "r" an executed tool
\* result carrying its turn-wide number, "s" a drained steering message,
\* "c" the compaction summary, "f" the final answer, "n" the interrupted
\* turn's one persisted record.

A == [t |-> "a"]
C == [t |-> "c"]
F == [t |-> "f"]
N == [t |-> "n"]
S == [t |-> "s"]
R(k) == [t |-> "r", n |-> k]

Cat(p, q) ==
    [i \in 1..(Len(p) + Len(q)) |-> IF i <= Len(p) THEN p[i] ELSE q[i - Len(p)]]
Count(seq, tag) == Len(SelectSeq(seq, LAMBDA e : e.t = tag))
Results(seq) == SelectSeq(seq, LAMBDA e : e.t = "r")

\* The number of the result the current batch settles next: one more than
\* the results the turn already holds.
ResultNo == Len(Results(suffix)) + 1

Init ==
    /\ phase = "boundary"
    /\ step = 0
    /\ batch_plan = 1
    /\ executed = 0
    /\ suffix = <<>>
    /\ compacted = FALSE
    /\ steer_queue = <<>>
    /\ injected = <<>>
    /\ next_msg = 1
    /\ handoff_q = FALSE
    /\ cancel = FALSE
    /\ outcome = "none"

-----------------------------------------------------------------------------
\* Environment arrivals, possible anywhere the turn is still running. None
\* has fairness, so the checker also explores turns they never disturb.

ArriveCancel ==
    /\ phase # "done"
    /\ ~cancel
    /\ cancel' = TRUE
    /\ UNCHANGED <<phase, step, batch_plan, executed, suffix, compacted,
                   steer_queue, injected, next_msg, handoff_q, outcome>>

ArriveSteer ==
    /\ phase # "done"
    /\ next_msg <= MaxMsgs
    /\ steer_queue' = Append(steer_queue, next_msg)
    /\ next_msg' = next_msg + 1
    /\ UNCHANGED <<phase, step, batch_plan, executed, suffix, compacted,
                   injected, handoff_q, cancel, outcome>>

ArriveHandoff ==
    /\ phase # "done"
    /\ ~handoff_q
    /\ handoff_q' = TRUE
    /\ UNCHANGED <<phase, step, batch_plan, executed, suffix, compacted,
                   steer_queue, injected, next_msg, cancel, outcome>>

Arrivals == ArriveCancel \/ ArriveSteer \/ ArriveHandoff

-----------------------------------------------------------------------------
\* Drain the steering queue exactly once: every queued id moves to the
\* suffix and to the injection ledger, in order. no_drain plants the take
\* that leaves the queue in place, so a later boundary drains it again.

DrainSuffix == Cat(suffix, [i \in 1..Len(steer_queue) |-> S])
DrainQueue == IF Bug = "no_drain" THEN steer_queue ELSE <<>>
DrainLedger == Cat(injected, steer_queue)

\* The interrupted persist writes one record, once per turn. resend_on_cancel
\* plants a loop that, after the interruption, clears the flag and goes back
\* to the step top without persisting, so the saved part can be sent again.
PersistInterrupted ==
    /\ outcome' = "interrupted"
    /\ phase' = IF Bug = "resend_on_cancel" THEN "boundary" ELSE "done"
    /\ suffix' = IF Bug = "resend_on_cancel" THEN suffix ELSE Append(suffix, N)
    /\ cancel' = IF Bug = "resend_on_cancel" THEN FALSE ELSE cancel
    /\ UNCHANGED <<step, batch_plan, executed, compacted, steer_queue,
                   injected, next_msg, handoff_q>>

\* The step-top cancel check (:7881). Immediate steering taken with kind
\* .cancelled continues the turn (append_immediate_steering_after_cancel
\* :305); otherwise the interrupted turn is persisted once and the loop
\* returns. The cancel flag stays set, so the next step top stops the turn.
BoundaryCancel ==
    /\ cancel
    /\ IF steer_queue # <<>>
       THEN /\ suffix' = DrainSuffix
            /\ steer_queue' = DrainQueue
            /\ injected' = DrainLedger
            /\ phase' = "preflight"
            /\ UNCHANGED <<step, batch_plan, executed, compacted, next_msg,
                           handoff_q, cancel, outcome>>
       ELSE PersistInterrupted

\* The step-top steering boundary with kind .model (:7910). A handoff ends
\* the turn so the queued prompt runs as its own turn
\* (finish_steering_handoff :188).
BoundarySteering ==
    /\ ~cancel
    /\ IF handoff_q
       THEN /\ outcome' = "handoff"
            /\ phase' = "done"
            /\ handoff_q' = FALSE
            /\ UNCHANGED <<step, batch_plan, executed, suffix, compacted,
                           steer_queue, injected, next_msg, cancel>>
       ELSE /\ suffix' = DrainSuffix
            /\ steer_queue' = DrainQueue
            /\ injected' = DrainLedger
            /\ phase' = "preflight"
            /\ UNCHANGED <<step, batch_plan, executed, compacted, next_msg,
                           handoff_q, cancel, outcome>>

Boundary ==
    /\ phase = "boundary"
    /\ IF cancel THEN BoundaryCancel ELSE BoundarySteering

\* The preflight decision (:8413). A due decision with new compactable
\* context runs compaction inside this step, before the send.
Preflight ==
    /\ phase = "preflight"
    /\ UNCHANGED <<steer_queue, injected, next_msg, handoff_q, cancel,
                   outcome, executed, batch_plan, compacted, step, suffix>>
    /\ \/ /\ ~compacted
          /\ phase' = "compacting"
       \/ /\ phase' = "sending"

\* A cancel observed while the summary runs settles the turn as interrupted
\* (:8500); nothing commits. cancel_during_compaction_lost plants the catch
\* that swallows the cancel and commits anyway.
CompactionCancelled ==
    /\ cancel
    /\ Bug # "cancel_during_compaction_lost"
    /\ PersistInterrupted
    /\ UNCHANGED compacted

\* The commit. A cancel arriving during publication does not unwind it
\* (:7200): the summary installs and the next step-top check stops the turn.
\* The installed suffix folds the entries older than this step into the
\* summary and keeps this step's assistant step, results, and steering.
\* drop_batch_on_compact plants the rebuild that loses the settled results
\* while keeping the assistant tool-call step: the summary swallows the
\* results the step already executed.
FoldedSuffix ==
    IF Bug = "drop_batch_on_compact"
    THEN Cat(<<C>>, SelectSeq(suffix, LAMBDA e : e.t # "r"))
    ELSE Cat(<<C>>, SelectSeq(suffix, LAMBDA e : e.t \in {"a", "r", "s"}))

CompactionCommit ==
    /\ Bug = "cancel_during_compaction_lost" \/ ~cancel
    /\ phase' = "postcheck"
    /\ compacted' = TRUE
    /\ suffix' = FoldedSuffix
    /\ UNCHANGED <<step, batch_plan, executed, steer_queue, injected,
                   next_msg, handoff_q, cancel, outcome>>

Compacting ==
    /\ phase = "compacting"
    /\ CompactionCancelled \/ CompactionCommit

\* The post-compaction steering recheck (:8603), then continue re-enters
\* the step top: the cancel check and the .model boundary run again before
\* the rebuilt request. skip_post_compaction_steering plants the rebuild
\* that never looks at the queue, so a message queued while compaction ran
\* waits for the reply after the rebuilt request.
Postcheck ==
    /\ phase = "postcheck"
    /\ IF Bug = "skip_post_compaction_steering"
       THEN UNCHANGED <<suffix, steer_queue, injected>>
       ELSE /\ suffix' = DrainSuffix
            /\ steer_queue' = DrainQueue
            /\ injected' = DrainLedger
    /\ phase' = "boundary"
    /\ UNCHANGED <<step, batch_plan, executed, compacted, next_msg,
                   handoff_q, cancel, outcome>>

\* A send needs room for what its reply appends: an assistant step and up
\* to two results, or the final answer. The bound prunes the state space;
\* it never changes what a running step does.
SendFits == Len(suffix) + 3 <= MaxSteps

\* The provider call. A cancel interrupts the send; everything earlier
\* steps and batches appended stays in the suffix.
Send ==
    /\ phase = "sending"
    /\ UNCHANGED <<compacted, steer_queue, injected, next_msg, handoff_q,
                   executed>>
    /\ IF cancel
       THEN PersistInterrupted
       ELSE /\ SendFits
            /\ step < MaxSends
            /\ step' = step + 1
            /\ UNCHANGED <<cancel, outcome>>
            /\ \/ /\ batch_plan' \in {1, 2}
                  /\ phase' = "batch"
                  /\ suffix' = Append(suffix, A)
               \/ /\ batch_plan' = 1
                  /\ phase' = "finalize"
                  /\ suffix' = Append(suffix, F)

\* One call of the batch settles and its result lands in the suffix before
\* the next call starts. A cancel between calls stops the batch; the
\* settled results stay (:11058, :11061).
ToolResult ==
    /\ phase = "batch"
    /\ executed < batch_plan
    /\ UNCHANGED <<step, batch_plan, compacted, steer_queue, injected,
                   next_msg, handoff_q>>
    /\ IF cancel
       THEN /\ outcome' = "interrupted"
            /\ phase' = IF Bug = "resend_on_cancel" THEN "boundary" ELSE "done"
            /\ suffix' = IF Bug = "resend_on_cancel"
                        THEN Append(suffix, R(ResultNo))
                        ELSE Append(Append(suffix, R(ResultNo)), N)
            /\ cancel' = IF Bug = "resend_on_cancel" THEN FALSE ELSE cancel
            /\ UNCHANGED executed
       ELSE /\ suffix' = Append(suffix, R(ResultNo))
            /\ UNCHANGED <<cancel, outcome>>
            /\ IF executed + 1 = batch_plan
               THEN /\ executed' = 0
                    /\ phase' = "boundary"
               ELSE /\ executed' = executed + 1
                    /\ phase' = "batch"

\* The finalize boundary with kind .finalizing (:12722, :12823). Guidance
\* continues this turn: the answer stays in the suffix and the loop takes
\* the next step. A handoff, or nothing pending, finishes the turn normally
\* and the queued prompt runs as the next turn. steering_pollutes_finalized
\* plants the terminal path that finishes the turn but drains the queue
\* into the finished turn's suffix anyway.
Finalize ==
    /\ phase = "finalize"
    /\ UNCHANGED <<step, batch_plan, executed, compacted, next_msg, cancel>>
    /\ IF steer_queue # <<>> /\ ~handoff_q
       THEN /\ suffix' = DrainSuffix
            /\ steer_queue' = DrainQueue
            /\ injected' = DrainLedger
            /\ phase' = "boundary"
            /\ UNCHANGED <<handoff_q, outcome>>
       ELSE /\ outcome' = IF handoff_q THEN "handoff" ELSE "answered"
            /\ phase' = "done"
            /\ handoff_q' = FALSE
            /\ suffix' = IF Bug = "steering_pollutes_finalized"
                         THEN DrainSuffix ELSE suffix
            /\ steer_queue' = IF Bug = "steering_pollutes_finalized"
                              THEN DrainQueue ELSE steer_queue
            /\ injected' = IF Bug = "steering_pollutes_finalized"
                           THEN DrainLedger ELSE injected

Loop == Boundary \/ Preflight \/ Compacting \/ Postcheck \/ Send \/
        ToolResult \/ Finalize

Ended == phase = "done" /\ UNCHANGED vars

Next == Arrivals \/ Loop \/ Ended

Fairness == WF_vars(Loop)

Spec == Init /\ [][Next]_vars /\ Fairness

Bounded == step <= MaxSends /\ Len(suffix) <= MaxSteps


-----------------------------------------------------------------------------

TypeOK ==
    /\ phase \in Phases
    /\ step \in 0..MaxSends
    /\ batch_plan \in 1..2
    /\ executed \in 0..2
    /\ \A i \in 1..Len(suffix) :
         \/ suffix[i].t \in {"a", "s", "c", "f", "n"}
         \/ /\ suffix[i].t = "r"
            /\ suffix[i].n \in 1..(2 * MaxSends)
    /\ compacted \in BOOLEAN
    /\ steer_queue \in Seq(1..MaxMsgs)
    /\ injected \in Seq(1..MaxMsgs)
    /\ next_msg \in 1..(MaxMsgs + 1)
    /\ handoff_q \in BOOLEAN
    /\ cancel \in BOOLEAN
    /\ outcome \in Outcomes

\* Rule 1 (ISSUE-86 P2): a compaction inside a step never loses the results
\* already executed. The turn's result ledger reads 1, 2, 3, ... in order at
\* every state, no step of the loop ever removes a settled result, and a
\* turn compacts at most once.
ResultsSurviveCompaction ==
    /\ LET rs == Results(suffix)
      IN \A i \in 1..Len(rs) : rs[i].n = i
    /\ Count(suffix, "c") <= 1

ResultsNeverShrink ==
    [][Len(Results(suffix')) >= Len(Results(suffix))]_vars

\* Rule 2: once the cancel flag is set the turn ends. The immediate-steering
\* continuation may take one more pass, but the flag stays set and the next
\* step top persists the interruption.
CancelEndsTurn == <>[](cancel => <>(phase = "done"))

\* Rule 2, save half: the interrupted persist happens exactly once and its
\* record is the last entry; no send follows an interruption, so the saved
\* part is never resent.
PersistOnceNoResend ==
    /\ Count(suffix, "n") <= 1
    /\ (Count(suffix, "n") = 1 => suffix[Len(suffix)].t = "n")

NoSendAfterInterrupt == [][outcome = "interrupted" => step' = step]_vars

\* Rule 3: steering is consumed exactly once. The injection ledger holds
\* each id at most once, and no id is both drained and still queued.
SteeringConsumedOnce ==
    /\ \A i, j \in 1..Len(injected) : i # j => injected[i] # injected[j]
    /\ \A i \in 1..Len(steer_queue), j \in 1..Len(injected) :
         steer_queue[i] # injected[j]

\* Rule 3, delivery half: steering queued while compaction runs rides the
\* rebuilt request. Leaving the postcheck, everything queued by then sits
\* drained in the suffix the rebuilt request carries; nothing that arrived
\* during the summary waits for the reply after it.
PostCompactionSteeringRides ==
    [][ /\ phase = "postcheck" /\ phase' = "boundary"
        => steer_queue' = <<>> /\ Count(suffix', "s") = Len(injected')]_vars

\* Rule 4: the finalize boundary's steering never pollutes a finished turn.
\* The terminal finish itself appends nothing: guidance continues the turn
\* before the finish, and a handoff finish leaves the queue for the next
\* turn instead of draining it into this one.
FinalizedTurnClean ==
    [][ /\ phase = "finalize" /\ phase' = "done"
        => suffix' = suffix]_vars

HandoffKeepsQueue ==
    [][outcome' = "handoff" => steer_queue' = steer_queue]_vars

\* Rule 5: cancel and compaction crossing. A cancel requested before the
\* summary commits aborts the compaction: no commit follows the request.
\* Only a cancel that lands after the commit leaves a summary installed,
\* and the next boundary then stops the turn (CancelEndsTurn,
\* NoSendAfterInterrupt). The commit re-checks the flag (orchestrator.zig
\* :7190, compactor.zig :192), so the design never commits under a cancel
\* the summary already saw.
CancelDuringSummaryAborts ==
    [][ /\ phase = "compacting" /\ cancel /\ phase' = "postcheck"
        => FALSE]_vars
=============================================================================
