#!/usr/bin/env python3
"""Narrow test selection for the inner loop (ISSUE-75, T-75 ruling).

Maps changed src/*.zig files to -Dtest-filter stems, refuses to guess on
broad changes, and fails on zero selected tests (the T-51 false-green).
CI Linux full runs remain the only merge authority.
"""
from __future__ import annotations

import argparse
import pathlib
import re
import subprocess
import sys
import tempfile

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]

FORCED_FULL_PREFIXES = ("src/core/shared/", "src/core/app/", "src/core/session_manager/")
FORCED_FULL_FILES = ("build.zig", "build.zig.zon", "src/main.zig")


class Plan:
    def __init__(self, kind: str, filters: list[str], reason: str = "") -> None:
        self.kind = kind  # narrow | full | empty
        self.filters = filters
        self.reason = reason
        self.exit_code = {"narrow": 0, "empty": 2, "full": 3}[kind]


def plan(paths: list[str], exists=None) -> Plan:
    if exists is None:
        exists = lambda p: (REPO_ROOT / p).exists()
    if not paths:
        return Plan("empty", [], "no changed files given")
    for p in paths:
        if p in FORCED_FULL_FILES or p.startswith(FORCED_FULL_PREFIXES):
            return Plan("full", [], f"{p} needs the full suite")
        if p.endswith(".zig") and not exists(p):
            return Plan("full", [], f"{p} is missing (deleted/renamed): reach cannot be derived")
    zig = [p for p in paths if p.startswith("src/") and p.endswith(".zig")]
    if not zig:
        return Plan("empty", [], "no src/*.zig changes")
    if len(paths) > 3:
        return Plan("full", [], "more than 3 changed files")
    # Top-level module directory = first level under src/ (core, mcp, ui, gateway).
    modules = {p.split("/")[1] for p in zig}
    if len(modules) >= 2:
        return Plan("full", [], "changes span 2+ top-level modules")
    stems = sorted({pathlib.PurePosixPath(p).stem for p in zig})
    return Plan("narrow", stems)


def build_command(p: Plan, cache_dir: str) -> list[str]:
    cmd = ["zig", "build", "test", "--cache-dir", cache_dir]
    cmd += [f"-Dtest-filter={f}" for f in p.filters]
    cmd += ["--summary", "all"]
    return cmd


# The bypass binaries (session manager, hook tests, fuzz seeds) are not
# filtered by -Dtest-filter; their fixed total is the false-green floor.
BYPASS_TOTAL = 25


def summary_ok(log: str, expected_min: int = 1) -> bool:
    m = re.search(r"Build Summary: (\d+)/(\d+) steps succeeded(?:; (\d+)/(\d+) tests passed(?: \((\d+) skipped\))?)?", log)
    if not m:
        return False
    if m.group(1) != m.group(2):
        return False
    if m.group(3) is None:
        # No tests clause: either all-cached (--warm, non-authoritative) or
        # a zero-match false green. Tell them apart by the bypass floor: the
        # unfiltered binaries always run 25 tests when anything ran at all.
        counts = [int(n) for n in re.findall(r"run test (\d+) pass", log)]
        if not counts:
            # Everything cached: cannot tell a zero-match green from a real
            # cached pass. Fail closed; cold runs and CI are the evidence.
            return False
        return sum(counts) > BYPASS_TOTAL
    passed, total = int(m.group(3)), int(m.group(4))
    skipped = int(m.group(5) or 0)
    if passed + skipped != total or total < expected_min:
        return False
    # Bypass binaries alone (the T-51 false green) must not count as a pass:
    # the filtered main binary has to contribute tests of its own.
    return total - BYPASS_TOTAL >= expected_min


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("paths", nargs="*", help="changed files (default: git diff --name-only HEAD)")
    ap.add_argument("--run", action="store_true", help="execute the narrow run and gate the summary")
    ap.add_argument("--warm", action="store_true", help="reuse the repo cache (red/green evidence must come from cold runs or CI)")
    args = ap.parse_args()
    paths = args.paths
    if not paths:
        out = subprocess.run(["git", "diff", "--name-only", "HEAD"], cwd=REPO_ROOT, capture_output=True, text=True, check=True)
        paths = [l for l in out.stdout.splitlines() if l.strip()]
    p = plan(paths)
    if p.kind == "empty":
        print(f"select_tests: {p.reason}; nothing to select", file=sys.stderr)
        return p.exit_code
    if p.kind == "full":
        print(f"select_tests: {p.reason}; run the full suite (CI Linux is the merge authority)", file=sys.stderr)
        return p.exit_code
    cache_dir = str(REPO_ROOT / ".zig-cache") if args.warm else tempfile.mkdtemp(prefix="fx-select-")
    cmd = build_command(p, cache_dir)
    print(" ".join(cmd))
    if args.warm:
        print("select_tests: cache reuse; red/green evidence must come from cold runs or CI", file=sys.stderr)
    if not args.run:
        return 0
    r = subprocess.run(cmd, cwd=REPO_ROOT, capture_output=True, text=True)
    sys.stdout.write(r.stdout)
    sys.stderr.write(r.stderr)
    if r.returncode != 0:
        return r.returncode
    if not summary_ok(r.stdout + r.stderr):
        print("select_tests: zero or uncounted selected tests (false-green guard)", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
