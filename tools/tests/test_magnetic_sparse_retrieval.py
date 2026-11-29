import sys
from pathlib import Path
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
import magnetic_sparse_retrieval as audit


def label(session, index, x, y):
    return audit.waypoint.Waypoint(session, index, index, x, y)


def feature(level):
    return {"status": "available", "vertical": level, "horizontal": level}


class MagneticSparseRetrievalTests(unittest.TestCase):
    def test_per_session_cell_medians_have_equal_weight_and_exclude_held_fold(self):
        held = label("held", 1, 1, 1)
        donor = [label("dense", index, 10, 10) for index in (1, 2, 3)]
        other = label("sparse", 1, 50, 50)
        missing = label("missing", 1, 350, 350)
        groups = {0: [held], 1: donor, 2: [other], 3: [missing]}
        samples = {p.feature_key: feature(v) for p, v in zip([held, *donor, other], [99, 1, 3, 5, 9])}
        samples[missing.feature_key] = {"status": "no_feature"}
        fingerprints, sessions = audit.fingerprints(groups, 0, samples)
        self.assertEqual(fingerprints, {(0, 0): {"vertical": 6, "horizontal": 6}})
        self.assertEqual(sessions, 2)

    def test_ranks_every_cell_and_breaks_exact_ties_in_row_major_order(self):
        point = label("query", 1, 50, 150)
        candidates = {(0, 1): feature(1), (1, 0): feature(1), (0, 0): feature(1)}
        result = audit.score_query(point, feature(1), candidates)
        self.assertEqual([row["cell"] for row in result["top_five"]], [(0, 0), (1, 0), (0, 1)])
        self.assertEqual(result["radii"][100]["candidate_centers_in_radius"], 2)
        self.assertEqual(result["radii"][100]["first_rank"], 1)
        self.assertAlmostEqual(result["radii"][100]["top"][1]["random_expectation"], 2/3)

    def test_random_expectation_and_explicit_denominators_for_missing_or_unsupported_queries(self):
        candidates = {(0, 0): feature(0), (10, 0): feature(9)}
        points = [label("available", 1, 50, 50), label("missing", 1, 50, 50),
                  label("available", 2, 3000, 3000)]
        rows = [audit.score_query(points[0], feature(0), candidates),
                audit.score_query(points[1], {"status": "no_feature"}, candidates),
                audit.score_query(points[2], feature(0), candidates)]
        metric = audit.summarize(rows)[0]
        for key, n in (("all_planned", 3), ("feature_available", 2), ("available_and_supported", 1)):
            self.assertEqual(metric[key]["n"], n)
            self.assertEqual(metric[key]["hits"], 1)
            self.assertEqual(metric[key]["expected_hits"], .5)
        self.assertEqual(metric["all_planned"]["equal_session_observed_rate"], .25)
        self.assertAlmostEqual(audit.random_hit(6, 2, 3), .8)
        self.assertEqual(audit.random_hit(2, 1, 5), 1)
        self.assertEqual(audit.random_hit(0, 0, 5), 0)
