import sys
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
import sequence_retrieval_audit as audit


class SequenceRetrievalAuditTests(unittest.TestCase):
    def test_compares_exact_tie_order_and_refinement_membership(self):
        far = {"x": 700, "y": 0}
        near = {"x": 50, "y": 0}
        other = {"x": 260, "y": 0}
        result = audit.score_query({
            "distanceCm": 720, "observations": 9, "mappedEndpoints": [far, near, other],
            "exhaustive": {"status": "ranked", "method": "exhaustive", "poses": 216, "elapsedMs": 2,
                           "endpoints": [far, near, other], "errorsUT": [1, 1, 2], "topFive": [far, near]},
            "bounded": {"status": "ranked", "method": "coarse_to_fine", "poses": 144, "elapsedMs": 1,
                        "endpoints": [far, other], "errorsUT": [1, 2], "topFive": [far, other]},
        }, (0, 0), True)
        exact, bounded = result["exhaustive"], result["bounded"]
        self.assertEqual(result["nearest_mapped_endpoint_cm"], 50)
        self.assertEqual(result["top5_overlap_within100cm"], 1)
        self.assertEqual(exact["radii"]["100"]["best_feasible"]["rank"], 2)
        self.assertEqual(exact["radii"]["100"]["best_feasible"]["rank_interval"], [1, 2])
        self.assertEqual(exact["remote_score_gap_ut"], 0)
        self.assertTrue(exact["radii"]["100"]["top3"])
        self.assertFalse(bounded["radii"]["100"]["tested_exact_best"])
        self.assertIsNone(bounded["radii"]["100"]["best_feasible"])
        self.assertTrue(bounded["radii"]["300"]["top3"])

    def test_original_waypoint_bracket_is_distinct_from_interpolated_ticks(self):
        with TemporaryDirectory() as temp:
            trace = Path(temp) / "route.txt"
            trace.write_text("# metadata\n3000\tTYPE_WAYPOINT\t2\t5\n1000\tTYPE_WAYPOINT\t1\t4\n", encoding="utf-8")
            self.assertEqual(audit.waypoint_bracket(trace, 1500), {
                "previous_age_ms": 500, "next_age_ms": 1500, "gap_ms": 2000,
            })
            self.assertEqual(audit.waypoint_bracket(trace, 3000)["gap_ms"], 0)
            self.assertIsNone(audit.waypoint_bracket(trace, 999))
