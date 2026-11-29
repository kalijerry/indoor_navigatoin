import sys
from pathlib import Path
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
import magnetic_edge_repeatability as audit


def label(session, ordinal, x, y=0):
    return audit.waypoint.Waypoint(session, ordinal * 100, ordinal, x, y)


def feature(timestamp, level):
    return {"timestampMs": timestamp, "sampleMs": timestamp, "status": "available",
            "vertical": level, "horizontal": level}


class MagneticEdgeRepeatabilityTests(unittest.TestCase):
    def setUp(self):
        self.query = audit.Edge(label("query", 1, 0), label("query", 2, 600))
        self.reversed_near = audit.Edge(label("donor", 1, 610), label("donor", 2, 10))
        self.reversed_remote = audit.Edge(label("donor", 4, 1600), label("donor", 5, 1000))

    def pair(self):
        near, reverse_near = audit.choose_near(self.query, [self.reversed_near, self.reversed_remote])
        remote, reverse_remote = audit.choose_remote(self.query, [self.reversed_near, self.reversed_remote], near)
        return audit.Pair(self.query, near, remote, reverse_near, reverse_remote)

    def test_orients_both_donor_edges_and_rejects_shared_ordinals_and_endpoint_leakage(self):
        near, reversed_near = audit.choose_near(self.query, [self.reversed_near])
        self.assertTrue(reversed_near)
        self.assertEqual(near.start.x_cm, 10)
        shared = audit.Edge(label("donor", 1, 1000), label("donor", 6, 1600))
        close = audit.Edge(label("donor", 7, 650), label("donor", 8, 1250))
        remote, reversed_remote = audit.choose_remote(self.query, [shared, close, self.reversed_remote], near)
        self.assertTrue(reversed_remote)
        self.assertEqual(remote.start.x_cm, 1000)
        self.assertEqual(remote.end.x_cm, 1600)

    def test_same_complete_six_samples_can_reverse_the_winner(self):
        pair = self.pair()
        points = [p for edge in (pair.query, pair.near, pair.remote) for p in (edge.start, edge.end)]
        samples = {p.feature_key: feature(p.timestamp_ms, v) for p, v in zip(points, [30, 40, 75, 85, 29, 45])}
        report, scored = audit.evaluate([pair], samples)
        measures = scored[0][1]
        self.assertAlmostEqual(measures["absolute"]["near_ut"], 45)
        self.assertAlmostEqual(measures["absolute"]["remote_ut"], 3)
        self.assertAlmostEqual(measures["temporal"]["near_ut"], 0)
        self.assertAlmostEqual(measures["temporal"]["remote_ut"], 6)
        self.assertEqual(report["paired_win_transitions"], {"remote->near": 1})
        self.assertEqual(report["analysis_scope"], "feasibility_only")

        samples[pair.remote.end.feature_key] = {"status": "stale"}
        report, scored = audit.evaluate([pair], samples)
        self.assertEqual(scored, [])
        self.assertEqual(report["excluded_by_feature_status"], {"remote_end:stale": 1})
        self.assertTrue(all(report["methods"][m]["mean_session_win_share"] is None for m in audit.METHODS))

    def test_requires_the_frozen_raw_feature_artifact(self):
        with self.assertRaisesRegex(ValueError, "wrong round-5"):
            audit.unpack_features(b"{}", {})
