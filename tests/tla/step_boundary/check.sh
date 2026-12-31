#!/bin/sh
# Model-check the crossing timings at the orchestrator's step boundary
# (src/core/agent/runtime/orchestrator.zig processQueuedPromptLoop):
# compaction x tool batch x cancel, and steering x the finalize boundary.
# ISSUE-86 P2; the acceptance authority for the P3 stage split.
#
# step-boundary.cfg and step-boundary-deep.cfg are the design and must pass.
# Each step-boundary-mutation-*.cfg plants one defect, and the rule it names
# must catch it:
#
#   drop-batch-on-compact        the rebuild loses the step's settled results   ResultsNeverShrink
#   resend-on-cancel             the interrupted turn goes back and sends again NoSendAfterInterrupt
#   no-drain                     a boundary takes steering but keeps it queued  SteeringConsumedOnce
#   skip-post-compaction-steering  the rebuilt request never sees queued steering PostCompactionSteeringRides
#   steering-pollutes-finalized  the terminal finish drains into the ended turn FinalizedTurnClean
#   cancel-during-compaction-lost  the summary catch swallows the cancel and commits CancelDuringSummaryAborts
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh step-boundary step-boundary-mutation-no-drain
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
set -eu

cd "$(dirname "$0")"
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
StepBoundary step-boundary -
StepBoundary step-boundary-deep -
StepBoundary step-boundary-mutation-drop-batch-on-compact ResultsNeverShrink
StepBoundary step-boundary-mutation-resend-on-cancel NoSendAfterInterrupt
StepBoundary step-boundary-mutation-no-drain SteeringConsumedOnce
StepBoundary step-boundary-mutation-skip-post-compaction-steering PostCompactionSteeringRides
StepBoundary step-boundary-mutation-steering-pollutes-finalized FinalizedTurnClean
StepBoundary step-boundary-mutation-cancel-during-compaction-lost CancelDuringSummaryAborts
VERDICTS
