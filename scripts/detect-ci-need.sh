#!/usr/bin/env bash
# Decide which of CI's long model checks a change needs.
#
# Usage: detect-ci-need.sh <base-revision> <head-revision>
#
# transcript_window: the TLA+ transcript window job model-checks
# tests/tla/transcript_window/ and drives the window's core along the model
# both ways. A pull request runs it only when it touches
# src/ui/transcript/transcript_window*, that model, its drivers in
# tests/tla/drivers/transcript_window/, or the driver code they share:
# tests/tla/drivers/lib/ and tests/tla/drivers/graph.mjs.
#
# It runs when the change touches build.zig, build.zig.zon,
# .github/workflows/ci.yml, or this script. A change to shared code the check
# also runs, such as the agent loop, is checked by the run on main. Set
# CI_NEED_REQUESTED to a reason to force the check.
#
# Writes transcript_window, true or false, to $GITHUB_OUTPUT and the reasons
# to $GITHUB_STEP_SUMMARY when those files are set. Exits non-zero when either
# revision cannot be read, so the check fails instead of passing without
# having looked at the change.
set -euo pipefail

if [ "$#" -ne 2 ]; then
  printf 'usage: %s <base-revision> <head-revision>\n' "$0" >&2
  exit 2
fi

base="$1"
head="$2"

transcript_window=false
transcript_window_reasons=()

require_transcript_window() {
  transcript_window=true
  transcript_window_reasons+=("$1")
}

for revision in "$base" "$head"; do
  if ! git rev-parse --verify --quiet "$revision^{commit}" >/dev/null; then
    printf 'error: cannot read revision %s; CI cannot decide which checks to run\n' "$revision" >&2
    exit 1
  fi
done

if ! changed_files="$(git diff --name-only --no-renames "$base" "$head")"; then
  printf 'error: git diff %s %s failed; CI cannot decide which checks to run\n' "$base" "$head" >&2
  exit 1
fi

if [ -n "${CI_NEED_REQUESTED:-}" ]; then
  require_transcript_window "$CI_NEED_REQUESTED"
fi

while IFS= read -r path; do
  [ -n "$path" ] || continue
  case "$path" in
    .github/workflows/ci.yml | scripts/detect-ci-need.sh)
      require_transcript_window "$path: the check changed" ;;
    build.zig | build.zig.zon)
      require_transcript_window "$path: build configuration changed" ;;
    tests/tla/drivers/lib/* | tests/tla/drivers/graph.mjs)
      require_transcript_window "$path: shared driver code changed" ;;
    tests/tla/drivers/transcript_window/*)
      require_transcript_window "$path: transcript window driver changed" ;;
    src/ui/transcript/transcript_window*)
      require_transcript_window "$path: transcript window code changed" ;;
    tests/tla/transcript_window/*)
      require_transcript_window "$path: transcript window model changed" ;;
  esac
done <<<"$changed_files"

if [ "$transcript_window" = true ]; then
  printf '%s check needed:\n' "transcript window"
  printf '  %s\n' "${transcript_window_reasons[@]}"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
      printf '### transcript window check runs\n\n'
      printf -- '- %s\n' "${transcript_window_reasons[@]}"
      printf '\n'
    } >>"$GITHUB_STEP_SUMMARY"
  fi
else
  printf 'No transcript window change; the transcript window check runs on main.\n'
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf 'No transcript window change; the transcript window check runs on main.\n\n' >>"$GITHUB_STEP_SUMMARY"
  fi
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  printf 'transcript_window=%s\n' "$transcript_window" >>"$GITHUB_OUTPUT"
fi
