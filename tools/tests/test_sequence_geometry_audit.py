import sys
from pathlib import Path
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
import sequence_geometry_audit as geometry


class SequenceGeometryAuditTests(unittest.TestCase):
    def test_similarity_aligns_relative_paths_anchored_at_final_point(self):
        fit, metrics = geometry.fit_similarity([(8, 10), (10, 10), (10, 11)],
                                               [(103, 94), (103, 100), (100, 100)])
        self.assertEqual(fit, [(103, 94), (103, 100), (100, 100)])
        self.assertAlmostEqual(metrics["scale"], 3)
        self.assertAlmostEqual(metrics["yaw_deg"], 90)
        self.assertAlmostEqual(metrics["yaw_offset_from_15deg_grid_deg"], 0)
        self.assertAlmostEqual(metrics["rms_cm"], 0)

    def test_reference_yaw_phase_changes_but_lengths_and_final_anchor_do_not(self):
        reference = [(7.0, 1.0), (7.0, 3.0)]
        aligned = geometry.reference_in_pdr_frame(reference, 20)
        self.assertEqual(aligned[-1], (0, 0))
        self.assertAlmostEqual(geometry.shape(aligned)["length_cm"], 2)
        self.assertAlmostEqual(aligned[0][0], -0.68404028665)
        self.assertAlmostEqual(aligned[0][1], -1.87938524157)

    def test_frozen_snapshot_ignores_timing_cost_but_rejects_changed_scores_and_stale_reads(self):
        arm = {"errorsUT": [2.0], "elapsedMs": 900}
        sample = {"motionMs": 1000, "magneticMs": 980}
        baseline = {"session": "frozen", "observationMs": 1000, "magneticSampleMs": 980, "audit": {
            "observations": 1, "distanceCm": 700, "mappedEndpoints": [], "bounded": arm, "exhaustive": arm,
        }}
        fresh = {**baseline, "audit": {**baseline["audit"], "samples": [sample],
                                      "exhaustive": {**arm, "elapsedMs": 1100}}}
        self.assertEqual(geometry.verify_snapshot(fresh, baseline), [sample])
        fresh["audit"]["exhaustive"]["errorsUT"] = [3.0]
        with self.assertRaisesRegex(ValueError, "changed baseline exhaustive"):
            geometry.verify_snapshot(fresh, baseline)
        fresh["audit"]["exhaustive"]["errorsUT"] = [2.0]
        sample["magneticMs"] = 500
        with self.assertRaisesRegex(ValueError, "inconsistent magnetic timing"):
            geometry.verify_snapshot(fresh, baseline)

    def test_score_ulp_tolerance_does_not_allow_rank_or_feasibility_changes(self):
        base = {"status": "ranked", "poses": 3, "endpoints": [1, 2, 3],
                "topFive": [1, 2], "errorsUT": [1.0, 1.0 + 1e-11, None]}
        candidate = {**base, "errorsUT": [1.0 + 1e-14, 1.0 + 1e-11, None]}
        self.assertLess(geometry.verify_pdr_scores(candidate, base), 1e-10)
        candidate["errorsUT"] = [1.0 + 2e-11, 1.0 + 1e-11, None]
        with self.assertRaisesRegex(ValueError, "rank order"):
            geometry.verify_pdr_scores(candidate, base)
        candidate["errorsUT"] = [1.0, 1.0 + 1e-11, 2.0]
        with self.assertRaisesRegex(ValueError, "score feasibility"):
            geometry.verify_pdr_scores(candidate, base)
