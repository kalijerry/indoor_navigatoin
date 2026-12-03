import csv
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))

import office_cold_audit as audit
from office_wall_replay import visual_alignment, visual_point


class NaturalAuditTests(unittest.TestCase):
    def score(self, rows, truth, entries):
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "track.csv"
            with path.open("w", newline="") as f:
                writer = csv.writer(f)
                writer.writerow("session run t_ms published converged est_x est_y ref_x ref_y".split())
                # Run 1 room-only rows can be converged but must not count as published points.
                for stamp, x in rows:
                    writer.writerow(("target", 1, stamp, int(x is not None), 1, x if x is not None else 999, 0, "", ""))
            return audit.natural_report(path, "target", 1, [(t, (0, 0)) for t in truth], entries)

    def test_coverage_labels_preserve_aligned_points(self):
        ref = [(100, (0, 0)), (600, (500, 0)), (1101, (500, 0))]
        cases = ((None, None, "missing_timestamp"), (99, None, "before_reference"),
                 (100, (0, 0), "aligned"), (350, (250, 0), "aligned"),
                 (601, None, "internal_gap"), (1101, (500, 0), "aligned"),
                 (1102, None, "after_reference"))
        for stamp, point, label in cases:
            with self.subTest(stamp=stamp):
                self.assertEqual(visual_alignment(ref, [t for t, _ in ref], stamp), (point, label))
                self.assertEqual(visual_point(ref, [t for t, _ in ref], stamp), point)
        self.assertEqual(visual_alignment([], [], 500), (None, "no_reference"))
        self.assertEqual(visual_alignment(ref[:1], [100], 100), ((0, 0), "aligned"))

    def test_first_publication_counts_do_not_promote_later_report(self):
        cases = (([(100, 2), (200, 2)], [200], "before_reference"),
                 ([(300, 2)], [200], "after_reference"),
                 ([(300, 2)], [200, 701], "internal_gap"),
                 ([(300, 2)], [], "no_reference"),
                 ([(300, None)], [300], "no_publication"),
                 ([(300, 2)], [300], "aligned"))
        for rows, truth, label in cases:
            with self.subTest(label=label):
                self.assertEqual(self.score(rows, truth, [])["first_publish_alignment"], {label: 1})

    def test_first_public_report_and_observed_near_to_far_history(self):
        rows = [(0, None), (100, 150), (300, 200), (500, 300), (700, 401)]
        s = self.score(rows, [t for t, _ in rows], [800])
        self.assertEqual(s["first_publish_near"], 1)
        self.assertAlmostEqual(s["first_publish_median_m"], 1.5)
        self.assertAlmostEqual(s["first_observed_near_median_s"], .1)
        self.assertEqual(s["entry_cases"]["near_then_far_contiguous_no_large_jump"], 1)

    def test_unscored_first_point_is_not_retrospectively_correct(self):
        s = self.score([(0, 150), (1000, 100), (1100, 450)], [1000, 1100], [1200])
        self.assertEqual(s["first_publish_scored"], 0)
        self.assertIsNone(s["first_publish_median_m"])
        self.assertEqual(s["runs_ever_scored_near"], 1)
        self.assertEqual(s["entry_cases"]["near_then_far_with_gap_or_jump"], 1)

    def test_no_reports_gaps_missing_reference_and_room_only_are_unknown(self):
        for rows, truth in (([(0, None), (100, None)], [0, 100]),
                            ([(0, 75), (1500, None)], [0, 1500]),
                            ([(0, None), (500, 20)], [0, 1250])):
            self.assertEqual(self.score(rows, truth, [1600])["entry_cases"]["no_recent_aligned_report"], 1)
        s = self.score([(0, 150), (100, None), (200, 400)], [0, 100, 200], [300])
        self.assertEqual(s["entry_cases"]["near_then_far_with_gap_or_jump"], 1)

    def test_no_future_information_and_threshold_boundaries(self):
        s = self.score([(0, 350), (100, 351), (200, 200)], [0, 100, 200], [50, 200, 250])
        for key in ("recent_2_to_3_5m", "far_without_earlier_observed_near", "recent_within_2m"):
            self.assertEqual(s["entry_cases"][key], 1)


class SequenceAuditTests(unittest.TestCase):
    def entry(self, stamp=500):
        p = lambda x: {"x": x, "y": 0}
        arm = {"endpoints": [p(15), p(415)], "errorsUT": [.1, .05], "topFive": [p(415), p(15)]}
        return {"session": "private-fixture", "observationMs": stamp, "magneticSampleMs": stamp - 5,
                "audit": {"mappedEndpoints": [p(15), p(415)], "bounded": dict(arm), "exhaustive": dict(arm),
                          "samples": [{"motionMs": stamp, "magneticMs": stamp - 5}], "observations": 1,
                          "distanceCm": 2100}}

    def score(self, entry=None, reference=None):
        return audit.score_sidecar([self.entry() if entry is None else entry], "private-fixture",
                                   [(500, (0, 0))] if reference is None else reference, [400, 500, 1500])

    def test_first_ready_probe_rank_and_temporal_eligibility(self):
        s = self.score()
        self.assertEqual((s["later_entries"], s["entries"]), (1, 3))
        self.assertFalse(s["bounded"]["top1"])
        self.assertTrue(s["bounded"]["top3"])
        self.assertEqual(s["bounded"]["stage"], "near_top5")
        text = json.dumps(s)
        for secret in ("private-fixture", "observationMs", "495", "415", "endpoints"):
            self.assertNotIn(secret, text)

    def test_absence_freshness_and_unscored_truth_not_counted_as_ranking_misses(self):
        e = self.entry()
        e.pop("audit")
        self.assertEqual(self.score(e)["status"], "no_ready_query")
        e = self.entry()
        e["audit"]["samples"][-1]["motionMs"] -= 1
        self.assertEqual(self.score(e)["status"], "no_fresh_sample_alignment")
        self.assertEqual(self.score(reference=[])["status"], "no_visual_alignment")

    def test_map_search_pruning_vs_low_ranking(self):
        e = self.entry()
        arm = e["audit"]["bounded"]
        arm.update(endpoints=arm["endpoints"][1:], errorsUT=[1.0], topFive=arm["topFive"][:1])
        self.assertEqual(self.score(e)["bounded"]["stage"], "near_endpoint_not_tested")
        e = self.entry()
        arm = e["audit"]["bounded"]
        arm.update(errorsUT=[None, .05], topFive=arm["topFive"][:1])
        self.assertEqual(self.score(e)["bounded"]["stage"], "near_tested_not_feasible")
        arm["errorsUT"][0] = 3.0
        self.assertEqual(self.score(e)["bounded"]["stage"], "near_feasible_not_top5")
        self.assertEqual(self.score(reference=[(500, (5000, 0))])["exhaustive"]["stage"], "no_mapped_endpoint_near")

    def test_wrapper_disposes_raw_files_and_strips_private_environment(self):
        with TemporaryDirectory() as d:
            def fake(args, *, env, stdout, stderr, timeout):
                self.assertNotIn("HPASS_KEY", env)
                self.assertNotIn("HPASS_URL", env)
                self.assertIn("--no-reference", args)
                self.assertNotIn("--oracle-start", args)
                path = Path(args[args.index("--sequence-audit-out") + 1])
                path.write_text(json.dumps([self.entry()]))
                return subprocess.CompletedProcess(args, 0)
            with patch.object(subprocess, "run", side_effect=fake):
                s = audit.sidecar_report(["eval"], Path("map"), [Path("survey")], Path("private-fixture"),
                                         [(500, (0, 0))], {**os.environ, "HPASS_KEY": "secret"}, Path(d), [800])
            self.assertEqual(s["status"], "scored")
            self.assertEqual(list(Path(d).iterdir()), [])


    def run_multi(self, payloads, reference, *, entries=(1000,), prefix=("eval",), clock=None):
        calls = []
        with TemporaryDirectory() as d:
            def fake(args, *, env, stdout, stderr, timeout):
                index = len(calls)
                calls.append((args, timeout))
                self.assertNotIn("HPASS_KEY", env)
                self.assertNotIn("HPASS_URL", env)
                self.assertEqual(args[args.index("--runs") + 1], "1")
                path = Path(args[args.index("--sequence-audit-out") + 1])
                item = payloads[index]
                if item == "time out":
                    raise subprocess.TimeoutExpired(prefix[0], timeout)
                if item == "missing output":
                    return subprocess.CompletedProcess(args, 0)
                path.write_text(json.dumps([item]))
                return subprocess.CompletedProcess(args, 0)

            def invoke():
                with patch.object(subprocess, "run", side_effect=fake):
                    return audit.sidecar_report(prefix, Path("map"), [Path("survey")], Path("private-fixture"),
                                                reference, {"HPASS_KEY": "secret"}, Path(d), entries,
                                                multi_query=True)

            if clock is not None:
                with patch.object(audit.time, "monotonic", side_effect=clock):
                    score = invoke()
            else:
                score = invoke()
            self.assertEqual(list(Path(d).iterdir()), [])
        return score, calls

    def test_deduplicates_actual_motion_tick_and_splits_pre_entry_denominator(self):
        s, calls = self.run_multi([self.entry(500), self.entry(500), self.entry(1600)],
                                  [(500, (0, 0)), (1600, (415, 0))],
                                  prefix=("/tools/swift", "run", "-c", "release", "hpass-eval"))
        self.assertEqual((s["planned"], s["attempted"], s["ready_attempts"], s["fresh_attempts"],
                          s["unique_fresh"], s["aligned"], s["aligned_before_an_entry"]), (3, 3, 3, 3, 2, 2, 1))
        self.assertEqual(s["query_states"], {"duplicate_sampled_tick": 1, "scored": 2})
        self.assertEqual(s["arms"]["bounded"]["all_aligned"], {
            "scored": 2, "top1": 1, "top3": 2, "top5": 2, "stages": {"near_top5": 2}})
        self.assertEqual(s["arms"]["exhaustive"]["before_an_entry"]["top1"], 0)
        self.assertNotIn("--skip-build", calls[0][0])
        self.assertNotIn("--sequence-audit-min-cm", calls[0][0])
        for (args, timeout), expected in zip(calls[1:], ("1200", "2000")):
            self.assertIn("--skip-build", args)
            self.assertEqual(args[args.index("--sequence-audit-min-cm") + 1], expected)
            self.assertLessEqual(timeout, audit.MULTI_PROBE_BUDGET_S)
        safe_text = json.dumps(s) + " ".join(audit._multi_report_lines(s))
        for private in ("private-fixture", "1600", "415", "500", "motionMs", "endpoints"):
            self.assertNotIn(private, safe_text)

    def test_stale_no_ready_and_unaligned_are_not_rank_misses(self):
        stale = self.entry(700)
        stale["magneticSampleMs"] = 10
        missing = self.entry(800)
        missing.pop("audit")
        result, _ = self.run_multi([missing, stale, self.entry(1200)], [])
        self.assertEqual((result["attempted"], result["ready_attempts"], result["fresh_attempts"],
                          result["unique_fresh"], result["aligned"]), (3, 2, 1, 1, 0))
        self.assertEqual(result["query_states"],
                         {"no_fresh_sample_alignment": 1, "no_ready_query": 1, "no_visual_alignment": 1})
        self.assertEqual(result["arms"]["bounded"]["all_aligned"]["scored"], 0)

    def test_probe_coverage_counts_unique_fresh_motion_ticks_only(self):
        result, _ = self.run_multi([self.entry(500), self.entry(700), self.entry(700)],
                                   [(600, (0, 0)), (1200, (0, 0))])
        self.assertEqual(result["unique_fresh"], 2)
        self.assertEqual(result["visual_alignment"], {"before_reference": 1, "internal_gap": 1})
        self.assertEqual(result["aligned"], 0)
        line = next(line for line in audit._multi_report_lines(result) if "Visual coverage" in line)
        self.assertNotIn("700", line)
        self.assertNotIn("1200", line)

    def test_budget_is_cumulative_and_missing_distance_is_invalid(self):
        distance_too_small = self.entry(1600)
        distance_too_small["audit"]["distanceCm"] = 1199
        s, calls = self.run_multi([self.entry(), distance_too_small],
                                  [(500, (0, 0))], clock=(100, 110, 170, 221))
        self.assertEqual([timeout for _, timeout in calls], [110, 50])
        self.assertEqual(s["query_states"],
                         {"budget_not_attempted": 1, "invalid_probe_distance": 1, "scored": 1})
        self.assertEqual((s["attempted"], s["ready_attempts"]), (2, 1))
        s, calls = self.run_multi(["time out"], [], clock=(100, 110, 222))
        self.assertEqual(s["query_states"], {"budget_not_attempted": 2, "timed_out": 1})
        self.assertEqual((s["attempted"], s["ready_attempts"]), (1, 0))


    def test_missing_evaluator_support_is_not_rank_failure(self):
        report, calls = self.run_multi(["missing output"], [])
        self.assertEqual(len(calls), 1)
        self.assertEqual(report["unavailable"], "evaluator_unavailable")
        self.assertEqual(report["query_states"], {"evaluator_not_attempted": 2, "evaluator_unavailable": 1})
        self.assertEqual((report["planned"], report["attempted"], report["ready_attempts"]), (3, 1, 0))
        self.assertIn("Probe unavailable", " ".join(audit._multi_report_lines(report)))


if __name__ == "__main__":
    unittest.main()
