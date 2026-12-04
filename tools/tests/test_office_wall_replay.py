"""Exercise the CI adapter without Swift, credentials or a real dataset."""
from contextlib import redirect_stdout
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import HTTPError
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools" / "lab"))

import office_wall_replay as replay  # noqa: E402


class OfficeWallReplayTests(unittest.TestCase):
    def test_recorded_ui_is_optional_and_counts_frozen_dots_separately(self):
        with tempfile.TemporaryDirectory() as td:
            old, new = Path(td) / "old", Path(td) / "new"
            new.mkdir()
            self.assertIsNone(replay.published_ui_summary([old, new]))
            (new / "ui.csv").write_text(
                "t_ms,x_cm,y_cm,converged,loc_state,unc_cm,jump_reason\n"
                "1000,,,0,searching,,\n"
                "1100,100,200,1,tracking,50,\n"
                "1200,100,200,0,lost,50,\n"
                "1300,425,200,1,tracking,50,recovery_after_lost\n"
                "1400,435,200,1,coasting,60,\n"
                "1500,765,200,1,tracking,70,unknown\n", encoding="utf-8")
            stats = replay.published_ui_summary([old, new])
        self.assertEqual(stats["sessions"], 1)
        self.assertEqual(stats["shown_share"], 0.833)
        self.assertEqual(stats["converged_share"], 0.667)
        self.assertEqual(stats["states"]["lost"], 1)
        self.assertEqual(stats["jumps_gt_3m"], 2)
        self.assertEqual(stats["jump_reasons"], {"recovery_after_lost": 1, "unknown": 1})

    def test_visual_scoring_uses_map_truth_and_refuses_to_bridge_gaps(self):
        with tempfile.TemporaryDirectory() as td:
            session = Path(td)
            (session / "review.csv").write_text(
                "t_ms,truth_x_cm,truth_y_cm,est_x_cm,est_y_cm\n"
                "1000,0,0,99,99\n1200,100,0,99,99\n2200,200,0,99,99\n"
                "2300,nan,0,99,99\n", encoding="utf-8")
            reference = replay.visual_reference(session)
        rows = [((0, 0), (20, 0), 1000, ""), ((0, 0), (150, 0), 1100, ""),
                ((0, 0), (0, 0), 1600, ""), ((0, 0), None, 2200, "")]
        stats = replay.visual_stats({("a", 1): rows, ("b", 1): rows}, {"a": reference})
        self.assertEqual((stats["scored"], stats["eligible"], stats["sessions"]), (2, 3, 1))
        self.assertAlmostEqual(stats["median_m"], 0.6)
        self.assertEqual(stats["p90_m"], 1.0)

    def test_paired_door_requires_reproduced_and_observable_movement(self):
        name = ("fixture-door", 1)
        ref = [(1000 + i * 200, (i * 60, 0)) for i in range(4)]
        def track(positions):
            return [((i * 60, 0), p, stamp, "") for i, ((stamp, _), p) in enumerate(zip(ref, positions))]
        old = {name: track([(0, 0)] * 4)}
        good = {name: track([p for _, p in ref])}
        missing = {name: track([(0, 0), None, None, (180, 0)])}
        jump = {name: track([(0, 0), (400, 0), (130, 0), (180, 0)])}
        self.assertEqual(replay.paired_door_regression(old, good, ref),
                         {"reproduced": 1, "cleared": 1, "unresolved": 0, "unobserved": 0})
        self.assertEqual(replay.paired_door_regression(old, missing, ref)["unobserved"], 1)
        self.assertEqual(replay.paired_door_regression(old, jump, ref)["unresolved"], 1)
        self.assertEqual(replay.paired_door_regression(good, good, ref)["reproduced"], 0)

    def test_visual_room_entry_does_not_accept_a_frozen_dot_or_jump(self):
        poly = [(0, 0), (400, 0), (400, 400), (0, 400)]
        ref = [(1000 + 200*i, (x, 50)) for i, x in enumerate([-80, -60, -40, 40, 60, 80])]
        def track(positions):
            return {("fixture-door", 1): [
                ((0, 0), point, t, "") for (t, _), point in zip(ref, positions)]}
        old = track([(-40, 50)] * len(ref))
        good = track([point for _, point in ref])
        jump = track([(-400, 50)] * 3 + [(40, 50), (60, 50), (80, 50)])
        missing = track([None] * 3 + [(40, 50), (60, 50), (80, 50)])
        too_early = track([(-80, 50), (40, 50), (50, 50), (40, 50), (60, 50), (80, 50)])
        self.assertIsNone(replay.labeled_entry_regression(old, good, ref, None))
        score = replay.labeled_entry_regression(old, good, ref, poly)
        self.assertEqual(score["entries"], 1)
        self.assertEqual([score[k]["matched"] for k in ("baseline", "candidate")], [0, 1])
        self.assertEqual(score["candidate"]["approach"], {
            "scored": 1, "median_m": 0.0, "within_1_5m": 1, "over_3_5m": 0,
            "ever_within_2m": 1, "prior_observed": 1})
        bad_approach = replay.labeled_entry_regression(old, jump, ref, poly)["candidate"]["approach"]
        self.assertEqual(bad_approach["median_m"], 3.6)
        self.assertEqual(bad_approach["over_3_5m"], 1)
        self.assertEqual(bad_approach["ever_within_2m"], 0)
        self.assertEqual(replay.labeled_entry_regression(old, jump, ref, poly)["candidate"]["matched"], 0)
        self.assertEqual(replay.labeled_entry_regression(old, too_early, ref, poly)["candidate"]["matched"], 0)
        self.assertEqual(replay.labeled_entry_regression(old, missing, ref, poly)["candidate"]["observed"], 0)

    def test_first_fix_reports_elapsed_time_and_walked_distance(self):
        with tempfile.TemporaryDirectory() as td:
            track = Path(td) / "odo.csv"
            track.write_text("session,run,t_ms,ref_x,ref_y,odo_x,odo_y,est_x,est_y,converged\n"
                             "a,1,1000,,,0,0,,,0\n"
                             "a,1,1250,,,30,0,,,0\n"
                             "a,1,2000,,,30,40,200,200,1\n"
                             "a,2,900,,,0,0,,,0\n", encoding="utf-8")
            stats = replay.aggregate(track, {("a", 1), ("a", 2)})
        self.assertEqual(stats["tracks_with_fix"], 1)
        self.assertEqual(stats["median_first_fix_s"], 1)
        self.assertEqual(stats["median_first_fix_m"], 0.7)
        self.assertEqual(stats["report_share"], 0.25)
        self.assertIsNone(stats["median_heading_spread_deg"])
        self.assertIsNone(stats["wall_hits"])
        self.assertIsNone(stats["coast_time_share"])
        self.assertIsNone(stats["longest_coast_m"])
        self.assertIsNone(stats["stall_classes"])

    def test_coast_aggregates_use_elapsed_time_and_break_at_tracking_or_run_boundary(self):
        with tempfile.TemporaryDirectory() as td:
            track = Path(td) / "odo.csv"
            header = "session,run,t_ms,ref_x,ref_y,odo_x,odo_y,est_x,est_y,converged,coasting\n"
            track.write_text(
                header + "a,1,1000,,,0,0,0,0,1,0\n"
                "a,1,1250,,,30,0,30,0,1,1\n"
                "a,1,1500,,,60,0,60,0,1,1\n"
                "a,1,2000,,,60,40,60,40,1,0\n"
                "a,1,2500,,,90,40,90,40,1,1\n"
                "a,2,1000,,,0,0,0,0,1,1\n"
                "a,2,1250,,,45,0,45,0,1,0\n", encoding="utf-8")
            stats = replay.aggregate(track, {("a", 1), ("a", 2)})
            track.write_text(header + "a,1,1000,,,0,0,0,0,1,0\n"
                             "a,1,1500,,,100,0,100,0,1,0\n", encoding="utf-8")
            no_coast = replay.aggregate(track, {("a", 1)})
        self.assertEqual(stats["coast_time_share"], 0.5714)
        self.assertEqual(stats["longest_coast_m"], 0.7)
        self.assertEqual(no_coast["coast_time_share"], 0)
        self.assertEqual(no_coast["longest_coast_m"], 0)

    def test_motion_aggregates_distinguish_no_predictions_and_zero_hits(self):
        with tempfile.TemporaryDirectory() as td:
            track = Path(td) / "odo.csv"
            header = ("session,run,t_ms,ref_x,ref_y,odo_x,odo_y,est_x,est_y,converged,"
                      "heading_spread_deg,wall_hits,wall_trials\n")
            idle = "a,1,1000,,,0,0,,,0,,,\n"
            track.write_text(header + idle, encoding="utf-8")
            unavailable = replay.aggregate(track, {("a", 1)})
            track.write_text(header + idle + "a,1,1250,,,30,0,,,0,85,0,10\n"
                             "a,1,1500,,,60,0,60,0,1,15,0,20\n", encoding="utf-8")
            stats = replay.aggregate(track, {("a", 1)})
        self.assertIsNone(unavailable["p90_heading_spread_deg"])
        self.assertIsNone(unavailable["wall_trials"])
        self.assertEqual(stats["median_heading_spread_deg"], 50)
        self.assertEqual(stats["p90_heading_spread_deg"], 85)
        self.assertEqual(stats["heading_spread_samples"], 2)
        self.assertEqual((stats["wall_hits"], stats["wall_trials"]), (0, 30))

    def test_stalls_count_long_plateaus_once_and_do_not_bridge_loss_or_time_gaps(self):
        def row(odo, shown, ms):
            return ((odo, 0), None if shown is None else (shown, 0), ms, "")

        rows = [row(0, 0, 0), row(60, 3, 500), row(120, 4, 900), row(240, 4, 1600),
                row(300, 35, 2000), row(355, 35, 2400), row(440, None, 2900), row(500, 35, 3300),
                row(600, 35, 6200), row(655, 35, 6500), row(710, 35, 6900)]
        self.assertEqual(replay.stall_count(rows), 2)
        self.assertIsNone(replay.stall_count([row(0, 0, None), row(200, 0, None)]))
        self.assertEqual(replay.stall_count([row(0, 0, 100), row(100, 30, 800)]), 0)

    def test_stall_classes_use_one_vote_per_full_plateau_and_keep_missing_separate(self):
        with tempfile.TemporaryDirectory() as td:
            track = Path(td) / "odo.csv"
            track.write_text(
                "session,run,t_ms,ref_x,ref_y,odo_x,odo_y,est_x,est_y,converged,coasting,wall_motion\n"
                "a,1,1000,,,0,0,0,0,1,0,\n"
                "a,1,1500,,,60,0,0,0,1,0,furniture:head_on:0:0:0\n"
                "a,1,2000,,,120,0,0,0,1,1,wall:grazing:1:0:1\n"
                "a,1,2500,,,180,0,0,0,1,1,wall:grazing:1:1:0\n"
                "a,1,3000,,,240,0,,,0,0,\n"
                "a,1,3500,,,300,0,100,0,1,1,\n"
                "a,1,4000,,,400,0,100,0,1,1,furniture:head_on:0:0:0\n"
                "a,2,1000,,,0,0,0,0,1,0,\n"
                "a,2,2000,,,100,0,0,0,1,0,\n", encoding="utf-8")
            stats = replay.aggregate(track, {("a", 1), ("a", 2)})
        self.assertEqual(stats["stall_count"], 3)
        self.assertEqual(stats["stall_classes"], [
            {"obstacle": "furniture", "approach": "head_on", "slide_attempted": "no", "lateral_attempted": "no",
             "below_global_retry_gate": "no", "coast": "coast", "count": 1},
            {"obstacle": "unavailable", "approach": "unavailable", "slide_attempted": "unavailable",
             "lateral_attempted": "unavailable", "below_global_retry_gate": "unavailable",
             "coast": "tracking", "count": 1},
            {"obstacle": "wall", "approach": "grazing", "slide_attempted": "yes", "lateral_attempted": "yes",
             "below_global_retry_gate": "yes", "coast": "mixed", "count": 1},
        ])

    def test_jump_reasons_use_the_landing_tick_and_separate_reporting_gaps(self):
        with tempfile.TemporaryDirectory() as td:
            track = Path(td) / "odo.csv"
            track.write_text(
                "session,run,t_ms,ref_x,ref_y,odo_x,odo_y,est_x,est_y,converged,jump_reason\n"
                "a,1,1000,,,0,0,900,0,1,reacquisition\n"  # First fix is not a jump.
                "a,1,1250,,,30,0,1200,0,1,coast_reanchor\n"  # Exactly 3 m, not counted.
                "a,1,1500,,,60,0,1550,0,1,cluster_switch\n"
                "a,1,1750,,,90,0,,,0,\n"
                "a,1,2000,,,120,0,1900,0,1,recovery_after_lost\n"
                "a,1,2250,,,150,0,2300,0,1,fixture-private-event\n"
                "a,1,2500,,,180,0,2700,0,1,\n", encoding="utf-8")
            stats = replay.aggregate(track, {("a", 1)})
        self.assertTrue(stats["jump_reasons_available"])
        self.assertEqual(stats["jumps_gt_3m"], 4)
        self.assertEqual(stats["jumps_after_reporting_gap"], 1)
        self.assertEqual(stats["jump_reasons"], {"cluster_switch": 1, "recovery_after_lost": 1, "unattributed": 2})

    def test_pairs_exact_windows_and_keeps_reporting_changes_unresolved(self):
        def rows(times, points, reason="challenger_relocation"):
            return [((0, 0), None if p is None else (p, 0), t, reason) for t, p in zip(times, points)]
        a = {
            ("private-fixture", 1): rows([100, 200], [0, 400]),
            ("private-fixture", 2): rows([100, 200], [0, 400]),
            ("private-fixture", 3): rows([100, 200], [0, 400]),
            ("private-fixture", 4): rows([100, 200], [0, 400]),
            ("private-fixture", 5): rows([100, 100], [0, 400]),
            ("private-fixture", 6): rows([100, 200], [0, 400]),
            ("separate-run", 1): rows([100, 200], [None, None]),
        }
        b = {
            ("private-fixture", 1): rows([100, 200], [25, 425], "unattributed"),
            ("private-fixture", 2): rows([100, 200], [0, 300], "unattributed"),
            ("private-fixture", 3): rows([100, 150, 200], [None, 0, 400], "unattributed"),
            ("private-fixture", 4): rows([100, 200], [0, None], "unattributed"),
            ("private-fixture", 5): rows([100, 200], [0, 400], "unattributed"),
            ("private-fixture", 6): rows([100, 200], [90, 600], "unattributed"),
            ("separate-run", 1): rows([100, 200], [0, 400], "unattributed"),
        }
        report = replay.paired_jump_windows(a, b)
        self.assertEqual(report["counts"], {
            "valid_tracks": 6, "invalid_timing_or_position_tracks": 1,
            "baseline_jumps": 5, "candidate_jumps": 4, "both_jump_on_same_report_window": 2,
            "baseline_only_on_same_report_window": 1, "baseline_overlapping_jump_window": 1,
            "candidate_overlapping_jump_window": 1, "baseline_unmatched_window": 1,
            "candidate_unmatched_window": 1,
        })
        self.assertEqual(report["reason_transitions"], [
            {"baseline": "challenger_relocation", "candidate": "unattributed",
             "endpoints_within_0_5m": within, "count": 1} for within in (False, True)
        ])
        self.assertNotIn("private-fixture", str(report))
        with self.assertRaisesRegex(replay.ReplayError, "Mismatched"):
            replay.paired_jump_windows(a, {})

    def test_fixture_is_unique_and_extra_metadata_matches(self):
        import json
        with tempfile.TemporaryDirectory() as directory:
            a, b = [Path(directory) / name for name in ("entry-a", "entry-b")]
            for p, mid in ((a, "correct"), (b, "other")):
                p.mkdir()
                (p / "meta.json").write_text(json.dumps({"map_id": mid}), encoding="utf-8")
            polygon = [(0, 0), (100, 0), (100, 100), (0, 100)]
            ref = [(1000 + i * 200, (x, 20)) for i, x in enumerate([-60, -40, -20, 20, 40, 60])]
            reviews = {a: ref, b: ref}
            self.assertEqual(replay.select_door_fixture([], [a, b], reviews, polygon, "correct")[:2],
                             (a, [1600]))
            self.assertIsNone(replay.select_door_fixture([], [a, b], reviews, polygon, "wrong")[0])
            self.assertIsNone(replay.select_door_fixture([b], [a], reviews, polygon, "correct")[0])

    def test_missing_secrets_are_a_successful_ci_skip(self):
        output = io.StringIO()
        with patch.dict(os.environ, {"HPASS_URL": "", "HPASS_KEY": ""}), redirect_stdout(output):
            self.assertIsNone(replay.main(["--prepare-only", "--format", "markdown"]))
        self.assertIn("skipped: no access", output.getvalue())

    def test_http_access_denied_and_service_errors_are_distinct(self):
        for status in (401, 403, 503):
            with self.subTest(status=status):
                output = io.StringIO()
                with patch.dict(os.environ, {"HPASS_URL": "office.invalid", "HPASS_KEY": "fixture-secret"}), \
                     patch.object(replay.urllib.request, "build_opener") as make_opener, redirect_stdout(output):
                    opener = make_opener.return_value
                    opener.open.side_effect = HTTPError("https://office.invalid", status, "private response", {}, None)
                    if status == 503:
                        with self.assertRaisesRegex(replay.ReplayError, "^Dataset endpoint returned HTTP 503$"):
                            replay.main(["--prepare-only", "--format", "markdown"])
                        self.assertEqual(output.getvalue(), "")
                    else:
                        self.assertIsNone(replay.main(["--prepare-only", "--format", "markdown"]))
                        self.assertIn("skipped: no access", output.getvalue())
                        with self.assertRaises(replay.DatasetAccessDenied):
                            replay.main(["--prepare-only"])
                    request = opener.open.call_args.args[0]
                    self.assertEqual(request.full_url, "https://office.invalid/api/datasets")
                    self.assertEqual(request.get_method(), "GET")
                    self.assertEqual(request.headers["Authorization"], "Bearer fixture-secret")
                    self.assertNotIn("private response", output.getvalue())
                    self.assertNotIn("fixture-secret", output.getvalue())

    def test_two_exact_revisions_and_an_aggregate_only_table(self):
        base, head = "a" * 40, "b" * 40
        archived = []
        packages = []

        def download(root, extra_live=()):
            self.assertEqual(list(extra_live), ["fixture-private-extra"])
            return (root / "map.json", [root / "fixture-survey"], [root / "fixture-private-live"],
                    [root / "fixture-private-extra"], "fixture-map")

        def git(argv, **kwargs):
            self.assertTrue(replay.PRIVATE_ENV.isdisjoint(kwargs["env"]))
            self.assertEqual(kwargs["stderr"], subprocess.DEVNULL)
            if argv[1] == "rev-parse":
                self.assertEqual(argv[-1][-9:], "^{commit}")
                ref = argv[-1][:-9]
                return (head if ref == "HEAD" else ref) + "\n"
            self.assertEqual(argv[1:3], ["archive", "--format=zip"])
            commit = argv[3]
            archived.append(commit)
            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w") as z:
                z.writestr("ios/HPASSKit/Sources/hpass-eval/main.swift", commit)
            return buf.getvalue()

        def swift(argv, **kwargs):
            self.assertTrue(replay.PRIVATE_ENV.isdisjoint(kwargs["env"]))
            self.assertEqual(kwargs["env"]["SWIFT_DETERMINISTIC_HASHING"], "1")
            self.assertEqual(kwargs["stderr"], subprocess.STDOUT)
            self.assertEqual(argv[argv.index("--runs") + 1], "3")
            self.assertIn("--no-reference", argv)
            self.assertNotIn("--oracle-start", argv)
            package = Path(argv[argv.index("--package-path") + 1])
            if "--scratch-path" in argv:
                self.assertEqual(package, ROOT / "ios/HPASSKit")
                scratch = Path(argv[argv.index("--scratch-path") + 1])
                self.assertFalse(scratch.is_relative_to(ROOT))
                commit = head
            else:
                commit = (package / "Sources/hpass-eval/main.swift").read_text(encoding="utf-8")
            packages.append(commit)
            track = Path(argv[argv.index("--odo-out") + 1])
            session = Path(argv[argv.index("--test") + 1]).name
            has_reasons = commit == head
            distance = 400 if commit == base or session == "fixture-private-extra" else 100
            with track.open("w", encoding="utf-8") as out:
                out.write("session,run,t_ms,ref_x,ref_y,odo_x,odo_y,est_x,est_y,converged"
                          + (",jump_reason,heading_spread_deg,wall_hits,wall_trials,coasting\n" if has_reasons else "\n"))
                for run in range(1, 4):
                    out.write(f"{session},{run},1000,,,0,0,0,0,1" + (",,,,,1\n" if has_reasons else "\n"))
                    out.write(f"{session},{run},1500,,,100,0,{distance},0,1"
                              + (f",challenger_relocation,{10 * run},2,10,0\n" if has_reasons else "\n"))
            print("private Swift diagnostics", file=kwargs["stdout"])
            return subprocess.CompletedProcess(argv, 0)

        output = io.StringIO()
        worktree_output = io.StringIO()
        with tempfile.TemporaryDirectory() as td, \
             patch.dict(os.environ, {"HPASS_URL": "office.invalid", "HPASS_KEY": "fixture-secret"}), \
             patch.object(replay, "download_dev", side_effect=download), \
             patch.object(replay.shutil, "which", return_value="swift"), \
             patch.object(replay.subprocess, "check_output", side_effect=git), \
             patch.object(replay.subprocess, "run", side_effect=swift), redirect_stdout(output):
            extra = Path(td) / "extra.txt"
            extra.write_text("fixture-private-extra\n", encoding="utf-8")
            replay.main(["--baseline", base, "--candidate", head, "--runs", "3", "--format", "markdown",
                         "--extra-live", str(extra)])
            with redirect_stdout(worktree_output):
                replay.main(["--baseline", base, "--candidate-worktree", "--format", "markdown",
                             "--extra-live", str(extra)])
        self.assertEqual(archived, [base, head, base])
        self.assertEqual(packages, [base, base, head, head] * 2)
        self.assertIn("| Candidate (worktree @ `bbbbbbbbbbbb`) |", worktree_output.getvalue())
        report = output.getvalue()
        self.assertIn("| Baseline (`aaaaaaaaaaaa`) | 3 | 4.000× | 100.0% |", report)
        self.assertIn("| Candidate (`bbbbbbbbbbbb`) | 0 | 1.000× | 100.0% |", report)
        self.assertIn("| Baseline | unavailable (older evaluator): 3 | 0 |", report)
        self.assertIn("| Candidate | none | 0 |", report)
        self.assertIn("| Candidate | `challenger_relocation`: 3 | 0 |", report)
        self.assertIn("| Baseline | unavailable | unavailable |", report)
        self.assertIn("| Candidate | 20.0 / 30.0 (n=3) | 6 / 30 (20.0%) |", report)
        self.assertIn("| Candidate | 100.0% | 1.00 |", report)
        self.assertIn("Baseline only on the same reported window: 3", report)
        self.assertIn("Same-window reason: `unavailable` → `challenger_relocation`: 3", report)
        for private in ("fixture-private-live", "fixture-private-extra", "fixture-survey",
                        "fixture-secret", "private Swift diagnostics"):
            self.assertNotIn(private, report)


if __name__ == "__main__":
    unittest.main()
