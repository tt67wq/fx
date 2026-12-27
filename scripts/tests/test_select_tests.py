from __future__ import annotations

import pathlib
import unittest

from scripts import select_tests as st


class SelectTests(unittest.TestCase):
    def test_single_file_outputs_its_stem_filter(self) -> None:
        plan = st.plan(["src/core/indexer/wildmatch.zig"])
        self.assertEqual(plan.kind, "narrow")
        self.assertEqual(plan.filters, ["wildmatch"])

    def test_multiple_filters_union(self) -> None:
        plan = st.plan(["src/core/indexer/wildmatch.zig", "src/core/recovery/recovery.zig"])
        self.assertEqual(plan.kind, "narrow")
        self.assertEqual(sorted(plan.filters), ["recovery", "wildmatch"])

    def test_non_src_changes_are_ignored_for_filters(self) -> None:
        plan = st.plan(["src/core/recovery/recovery.zig", "README.md"])
        self.assertEqual(plan.kind, "narrow")
        self.assertEqual(plan.filters, ["recovery"])

    def test_empty_input_is_exit_2(self) -> None:
        plan = st.plan([])
        self.assertEqual(plan.kind, "empty")
        self.assertEqual(plan.exit_code, 2)

    def test_no_zig_changes_is_exit_2(self) -> None:
        plan = st.plan(["README.md", "docs/x.md"])
        self.assertEqual(plan.kind, "empty")
        self.assertEqual(plan.exit_code, 2)

    def test_forced_full_list(self) -> None:
        for path in [
            "build.zig",
            "build.zig.zon",
            "src/main.zig",
            "src/core/shared/io.zig",
            "src/core/app/app_lifecycle.zig",
            "src/core/session_manager/session_manager.zig",
        ]:
            plan = st.plan([path])
            self.assertEqual(plan.kind, "full", path)
            self.assertEqual(plan.exit_code, 3, path)

    def test_more_than_three_files_is_full(self) -> None:
        plan = st.plan([
            "src/core/indexer/wildmatch.zig",
            "src/core/indexer/tree.zig",
            "src/core/indexer/scan.zig",
            "src/core/indexer/layout.zig",
        ])
        self.assertEqual(plan.kind, "full")
        self.assertEqual(plan.exit_code, 3)

    def test_two_top_modules_is_full(self) -> None:
        plan = st.plan(["src/core/indexer/wildmatch.zig", "src/gateway/http.zig"])
        self.assertEqual(plan.kind, "full")
        self.assertEqual(plan.exit_code, 3)

    def test_missing_file_is_full_fail_closed(self) -> None:
        plan = st.plan(["src/no_such_file.zig"], exists=lambda p: False)
        self.assertEqual(plan.kind, "full")
        self.assertEqual(plan.exit_code, 3)

    def test_deleted_file_detected_by_default_exists(self) -> None:
        # fail-closed: a missing/deleted path forces the full suite (exit 3),
        # never a silent narrow pass.
        plan = st.plan(["src/definitely_not_here_75.zig"])
        self.assertEqual(plan.kind, "full")
        self.assertEqual(plan.exit_code, 3)

    def test_build_command_shape(self) -> None:
        plan = st.plan(["src/core/indexer/wildmatch.zig"])
        cmd = st.build_command(plan, cache_dir="/tmp/x")
        self.assertEqual(cmd[:3], ["zig", "build", "test"])
        self.assertIn("--cache-dir", cmd)
        self.assertIn("/tmp/x", cmd)
        self.assertIn("-Dtest-filter=wildmatch", cmd)
        self.assertEqual(cmd[-2:], ["--summary", "all"])

    def test_summary_zero_selected_is_failure(self) -> None:
        # The false-green shape: steps succeed, bypass binaries report 25/25,
        # but the filtered exe test binary ran zero tests.
        log = (
            "Build Summary: 23/23 steps succeeded; 25/25 tests passed\n"
            "+- run test 25 pass (25 total) 472ms MaxRSS:4M\n"
        )
        self.assertFalse(st.summary_ok(log, expected_min=1))

    def test_summary_matching_count_passes(self) -> None:
        log = (
            "Build Summary: 23/23 steps succeeded; 30/30 tests passed\n"
            "+- run test 5 pass (5 total) 100ms MaxRSS:4M\n"
            "+- run test 25 pass (25 total) 472ms MaxRSS:4M\n"
        )
        self.assertTrue(st.summary_ok(log, expected_min=1))

    def test_summary_with_skipped_clause_passes(self) -> None:
        log = "Build Summary: 23/23 steps succeeded; 295/300 tests passed (5 skipped)\n"
        self.assertTrue(st.summary_ok(log, expected_min=1))

    def test_summary_cached_shape_without_clause_passes(self) -> None:
        # --warm cached rerun with real work: no tests clause, but run lines
        # show more than the 25 bypass tests.
        log = (
            "Build Summary: 23/23 steps succeeded\ntest success\n"
            "+- run test 30 pass (30 total) 100ms\n"
            "+- run test 25 pass (25 total) 472ms\n"
        )
        self.assertTrue(st.summary_ok(log, expected_min=1))

    def test_summary_all_cached_without_counts_fails_closed(self) -> None:
        log = "Build Summary: 23/23 steps succeeded\ntest success\n+- run test cached\n"
        self.assertFalse(st.summary_ok(log, expected_min=1))

    def test_summary_no_clause_bypass_only_fails(self) -> None:
        # Zero-match false green, all-cached shape: only bypass binaries ran.
        log = (
            "Build Summary: 23/23 steps succeeded\ntest success\n"
            "+- run test 25 pass (25 total) 472ms\n"
            "+- run test cached\n"
        )
        self.assertFalse(st.summary_ok(log, expected_min=1))

    def test_summary_failure_line_fails(self) -> None:
        log = "Build Summary: 20/23 steps succeeded; 5/30 tests passed, 25 failed\n"
        self.assertFalse(st.summary_ok(log, expected_min=1))


if __name__ == "__main__":
    unittest.main()
