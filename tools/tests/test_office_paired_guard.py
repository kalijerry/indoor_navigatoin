import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

LAB = Path(__file__).resolve().parents[1] / "lab"
sys.path.insert(0, str(LAB))
import office_paired_guard as guard


def fixture():
    r = dict(dataset="office-v1", baseline_commit="a" * 40, candidate_commit="b" * 40,
             runs_per_session=3, dev_survey=2, dev_live=4, extra_live=2, door_regression_missing=False)
    for rev in ("baseline", "candidate"):
        for prefix in ("", "extra_"):
            visual = (dict(sessions=1, eligible=40, scored=14, median_m=1.3, p90_m=2.1,
                           door_regression=dict(runs=3, stalls=5 if rev == "baseline" else 0)) if prefix else
                      dict(sessions=0, eligible=0, scored=0, median_m=None, p90_m=None, door_regression=None))
            r[prefix + rev] = dict(report_share=.541, jumps_gt_3m=2, fused_pdr_ratio=.91, visual=visual)
    r["labeled_entry"] = dict(entries=2, baseline=dict(matched=0, observed=2, eligible=6),
                              candidate=dict(matched=6, observed=6, eligible=6))
    r["paired_door_regression"] = dict(reproduced=5, cleared=5, unresolved=0, unobserved=0)
    return r


class OfficePairedGuardTests(unittest.TestCase):
    def cli(self, payload, filename="aggregate.json", **opts):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / filename
            path.write_text(payload, encoding="utf-8")
            args = {"baseline": "a" * 40, "candidate": "b" * 40, "dev-live": 4, "extra-live": 2} | opts
            result = subprocess.run([sys.executable, str(LAB / "office_paired_guard.py"), str(path),
                                     *(item for k, v in args.items() for item in ("--" + k, str(v)))],
                                    capture_output=True, text=True, timeout=10)
            self.assertEqual(result.stderr, "")
            return result.returncode, result.stdout

    def test_cli_success_metrics_and_no_truth_explicitly_separate(self):
        code, out = self.cli(json.dumps(fixture()))
        self.assertEqual(code, 0)
        for text in ("office-v1 dev: PASS", "office-live-extra: PASS", "natural R3: PASS",
                     "n/a (no truth)", "1.30/2.10 m", "0/6 -> 6/6"):
            self.assertIn(text, out)

    def test_review_flags_do_not_impose_an_unrequested_metric_threshold(self):
        r = fixture()
        r["extra_candidate"]["visual"].update(median_m=1.5, p90_m=2.4)
        r["extra_candidate"]["fused_pdr_ratio"] = .85
        code, out = self.cli(json.dumps(r))
        self.assertEqual(code, 0)
        self.assertIn("REVIEW: error increased: median +0.2 m, P90 +0.3 m", out)
        self.assertIn("delta -0.060, PDR not truth", out)

    def test_cli_partial_or_stale_reports(self):
        for mutate, expected in (
            (lambda r: r.update(candidate_commit="d" * 40), "provenance: UNKNOWN"),
            (lambda r: r.update(candidate_worktree=True), "provenance: UNKNOWN"),
            (lambda r: r.update(dataset="other"), "provenance: UNKNOWN"),
            (lambda r: r.update(runs_per_session=1), "provenance: UNKNOWN"),
            (lambda r: r.update(extra_live_missing=1), "office-live-extra: UNKNOWN"),
            (lambda r: r.pop("extra_candidate"), "office-live-extra: UNKNOWN"),
            (lambda r: r.update(dev_live=1), "office-v1 dev: UNKNOWN"),
            (lambda r: r.update(door_regression_missing=True), "natural R3: UNKNOWN"),
            (lambda r: r.pop("labeled_entry"), "natural R3: UNKNOWN"),
        ):
            with self.subTest(expected=expected):
                r = fixture()
                mutate(r)
                code, out = self.cli(json.dumps(r))
                self.assertEqual(code, 1)
                self.assertIn(expected, out)

    def test_invalid_payload_is_sanitized(self):
        for msg in ("skipped: no access", '{"a": 1, "a": 2}', "[]"):
            code, out = self.cli(msg, filename="private-input-name.json")
            self.assertEqual(code, 1)
            self.assertNotIn("private-input-name", out)
            self.assertNotIn(msg, out)

    def test_no_cross_cohort_or_cross_gate_compensation(self):
        r = fixture()
        r["candidate"]["report_share"] = .560
        r["extra_candidate"].update(report_share=.516, jumps_gt_3m=0)
        code, out = self.cli(json.dumps(r))
        self.assertEqual(code, 1)
        self.assertIn("office-v1 dev: PASS", out)
        self.assertIn("office-live-extra: FAIL: coverage", out)
        self.assertIn("natural R3: PASS", out)

    def test_more_jumps_fails_even_at_higher_coverage(self):
        for prefix in ("", "extra_"):
            r = fixture()
            r[prefix + "candidate"].update(report_share=.570, jumps_gt_3m=3)
            with self.assertRaises(guard.Regression):
                guard.cohort(r, prefix, r["extra_live" if prefix else "dev_live"])

    def test_rounded_coverage_boundary_is_not_a_false_pass(self):
        r = fixture()
        r["candidate"]["report_share"] = .532
        guard.cohort(r, "", 4)  # possible loss no greater than 1.0 pp
        r["candidate"]["report_share"] = .531  # nominal 1.0 pp, raw counts unknown
        with self.assertRaises(guard.Unknown):
            guard.cohort(r, "", 4)

    def test_absent_visual_scoring_and_malformed_counters_do_not_pass(self):
        for key, value in (("eligible", None), ("scored", 0), ("scored", 42),
                           ("median_m", float("nan")), ("p90_m", float("inf")), ("median_m", 8)):
            r = fixture()
            r["extra_candidate"]["visual"][key] = value
            with self.assertRaises(guard.Unknown):
                guard.cohort(r, "extra_", 2)
        for key, value in (("jumps_gt_3m", True), ("fused_pdr_ratio", None), ("report_share", 1.1)):
            r = fixture()
            r["candidate"][key] = value
            with self.assertRaises(guard.Unknown):
                guard.cohort(r, "", 4)
        for mutate in (
            lambda r: r["candidate"]["visual"].pop("median_m"),
            lambda r: r["extra_candidate"]["visual"].update(eligible=41),
        ):
            r = fixture()
            mutate(r)
            with self.assertRaises(guard.Unknown):
                for prefix, n in (("", 4), ("extra_", 2)):
                    guard.cohort(r, prefix, n)

    def test_entry_requirements_are_not_satisfied_by_controls_or_subset(self):
        for mutate, error in (
            (lambda r: r.update(known_start_control=r.pop("labeled_entry")), guard.Unknown),
            (lambda r: r["labeled_entry"].update(entries=1), guard.Unknown),
            (lambda r: r["labeled_entry"]["candidate"].update(matched=3, observed=3, eligible=3), guard.Unknown),
            (lambda r: r["labeled_entry"]["candidate"].update(observed=5), guard.Unknown),
            (lambda r: r["labeled_entry"]["candidate"].update(matched=0), guard.Regression),
        ):
            r = fixture()
            mutate(r)
            with self.assertRaises(error):
                guard.natural_r3(r, 2, 3)

    def test_matched_entry_does_not_prove_clearance_or_absence_of_new_stalls(self):
        for mutate, error in (
            (lambda r: r["paired_door_regression"].update(reproduced=0, cleared=0), guard.Unknown),
            (lambda r: r["paired_door_regression"].update(cleared=4), guard.Unknown),
            (lambda r: r["paired_door_regression"].update(cleared=4, unobserved=1), guard.Unknown),
            (lambda r: r["paired_door_regression"].update(cleared=4, unresolved=1), guard.Regression),
            (lambda r: r["extra_candidate"]["visual"]["door_regression"].update(stalls=1), guard.Regression),
            (lambda r: r["extra_baseline"]["visual"]["door_regression"].update(stalls=6), guard.Unknown),
            (lambda r: r["extra_candidate"]["visual"]["door_regression"].update(runs=2), guard.Unknown),
        ):
            r = fixture()
            mutate(r)
            with self.assertRaises(error):
                guard.natural_r3(r, 2, 3)


if __name__ == "__main__":
    unittest.main()
