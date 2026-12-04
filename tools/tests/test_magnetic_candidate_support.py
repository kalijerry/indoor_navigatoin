import math
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"lab"))
import magnetic_candidate_support as m


class CandidateSupportTests(unittest.TestCase):
    def test_vertical_and_horizontal_use_attitude_and_reject_bad_values(self):
        self.assertEqual(m.gravity_features((3, 4, -12), (0, 0, 0)), (13, -12, 5))
        total, vertical, horizontal = m.gravity_features((1, 7, 0), (math.sqrt(0.5), 0, 0))
        self.assertAlmostEqual(total, math.sqrt(50))
        self.assertAlmostEqual(vertical, 7)
        self.assertAlmostEqual(horizontal, 1)
        self.assertIsNone(m.gravity_features((1, 7, 0), (2, 0, 0)))
        self.assertIsNone(m.gravity_features((math.nan, 7, 0), (0, 0, 0)))

    def test_alignment_does_not_peek_or_bridge_old_attitude(self):
        rows = [(t, (3, 4, -12)) for t in (990, 1000, 1150, 1151, 1500)]
        attitudes = [(t, (0, 0, 0)) for t in (1000, 1501)]
        self.assertEqual([t for t, _ in m.causal_features(rows, attitudes)], [1000, 1150])

    def test_descriptor_uses_exactly_causal_bins_and_refuses_gaps(self):
        t = tuple(range(100, 8401, 100))
        f = tuple((i, i, i) for i in range(len(t)))
        self.assertEqual([x[0] for x in m.Trace(t, f, ()).descriptor(8000)], [9.5, 29.5, 49.5, 69.5])
        keep = [i for i, v in enumerate(t) if not 1200 <= v <= 1800]
        self.assertIsNone(m.Trace(tuple(t[i] for i in keep), tuple(f[i] for i in keep), ()).descriptor(8000))

    def test_training_interpolation_only_brackets_short_gaps(self):
        points = [(0, (0, 0)), (2500, (100, 50)), (18000, (120, 40))]
        self.assertEqual(list(m.interpolated_build_points(points)),
                         [(1000, (40, 20)), (2000, (80, 40))])

    def test_vector_shape_can_rank_differently_on_same_bank(self):
        q = tuple((10, k, 0) for k in (0, 10, 20, 30))
        bad = tuple((10, 30, 0) for _ in range(4))
        good = tuple((11, k, 0) for k in (1, 11, 21, 31))
        bank = [(bad, (1000, 0)), (good, (0, 0)), (good, (80, 0))]
        self.assertEqual(m.shortlist(q, bank, (0,), False), [(1000, 0), (0, 0)])
        self.assertEqual(m.shortlist(q, bank, (1, 2), True), [(0, 0), (1000, 0)])

    def test_denominator_counts_abstentions_and_does_not_emit_route_names(self):
        ts = tuple(range(100, 8001, 100))
        f = ((0, 0, 0),)*len(ts)
        trace = m.Trace(ts, f, ())
        near = (trace.descriptor(8000), (0, 0))
        rows = [("private-test-marker", 8000, (0, 0)), ("private-test-marker", None, None),
                ("same-query", 8000, None), ("private-test-marker", 100, (0, 0))]
        result = m.score(rows, lambda _: trace, {False: [near], True: [near]})
        self.assertEqual(result["queries_including_unavailable"], 4)
        self.assertEqual(result["distinct_ranked_route_clocks"], 1)
        self.assertEqual(result["arms"]["dense_vector_sequence"]["top5_near"], 1)
        self.assertNotIn("private-test-marker", str(result))

    def test_manifest_refuses_build_test_overlap_before_opening_data(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d)/"m.json"
            path.write_text('{"build":["same"],"test":["same"],"drift":"imu","flip_y":true}')
            with self.assertRaisesRegex(ValueError, "disjoint"):
                m.evaluate(Path(d), path, Path(d)/"no-track")


if __name__ == "__main__":
    unittest.main()
