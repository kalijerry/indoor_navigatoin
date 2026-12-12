import math
from pathlib import Path
import sys
import unittest

try:
    import numpy as np
except ModuleNotFoundError as exc:
    if exc.name != "numpy":
        raise
    raise unittest.SkipTest("numpy is needed for local vector refinement") from exc

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
from blind_vector_sequence import Candidate, QuerySequence, VectorIndex
from vector_local_refinement import LocalRefiner, MAX_SCALE_CHANGE, MAX_TRANSLATION_CM, MAX_YAW_DEG


class LocalRefinementTests(unittest.TestCase):
    # Unevenly spaced PDR points on a mostly horizontal approach. The final
    # destination is given only to generate and score the synthetic data.
    path = np.array([(-580, -180), (-510, -155), (-420, -180), (-360, -170),
                     (-240, -80), (-154, -80), (-83, -20), (0, 0)])

    @staticmethod
    def field(points):
        x, y = points.T / 100
        return np.column_stack((12 + 2.8*x + 1.3*y, 17 + 0.8*x - 2*y, 39 + x + 3.8*y))

    @classmethod
    def rows(cls):
        xs, ys = np.meshgrid(np.arange(-8, 9) * 100.0 + 50, np.arange(-8, 9) * 100.0 + 50)
        points = np.column_stack((xs.ravel(), ys.ravel()))
        return np.column_stack((points, cls.field(points)))

    @classmethod
    def query(cls, endpoint, yaw, scale):
        a = math.radians(yaw)
        c, s = math.cos(a), math.sin(a)
        rotation = np.array(((c, s), (-s, c)))
        mapped = cls.field(endpoint + scale * (cls.path @ rotation))
        field = np.column_stack((mapped[:, :2] @ rotation.T, mapped[:, 2]))
        return QuerySequence(cls.path + (592, 955), field, 1)

    def test_refines_non_cell_center_and_pose_using_uneven_path(self):
        rows = self.rows()
        index = VectorIndex([rows, rows])
        engine = LocalRefiner(index)
        cases = [
            (np.array((183, 216)), 4.6, 1.032),
            (np.array((135, 173)), 356, 0.96),
            (np.array((187, 215)), 7.4, 1.072),
        ]
        for destination, yaw, scale in cases:
            with self.subTest(destination=destination):
                query = self.query(destination, yaw, scale)
                match = index.search(query).vector
                self.assertEqual(match.status, "unique")
                best = match.candidates[0]
                refined = engine.refine(query, best)
                original_error = math.dist(destination, (best.x_cm, best.y_cm))
                new_error = math.dist(destination, (refined.x_cm, refined.y_cm))
                self.assertLess(new_error, 25)
                self.assertLess(new_error, original_error / 2)
                self.assertLess(abs(math.remainder(refined.yaw_deg - yaw, 360)), 1)
                self.assertLess(abs(refined.scale - scale), abs(best.scale - scale))
                self.assertEqual((refined.score, refined.coverage), (best.score, best.coverage))
                self.assertEqual(refined, engine.refine(query, best))

    def test_centroids_reproduce_measurements_and_have_continuous_neighborhood(self):
        rows = [(99.9, 99.9, 12, 22, 43), (100.1, 87.5, 23, 27, 48)]
        engine = LocalRefiner(VectorIndex([rows, rows]))
        points = np.array([[(99.9, 99.9), (100.1, 87.5), (100, 93.7),
                            (100.000001, 93.7), (-300, -300)]])
        field, supported = engine._sample(points)
        np.testing.assert_allclose(field[0, :2], np.array(rows)[:, 2:], atol=1e-12)
        np.testing.assert_allclose(field[0, 2], field[0, 3], atol=1e-5)
        np.testing.assert_array_equal(supported[0], (True, True, True, True, False))

    def test_flat_field_keeps_the_original_pose(self):
        rows = self.rows()
        rows[:, 2:] = (0, 0, 43)
        index = VectorIndex([rows, rows])
        query = QuerySequence(self.path, np.tile((0, 0, 43), (len(self.path), 1)), 1)
        match = index.search(query).vector
        best = match.candidates[0]
        self.assertEqual(match.status, "ambiguous")
        self.assertIs(LocalRefiner(index).refine(query, best), best)

    def test_remote_twin_stays_in_the_frozen_ambiguous_result(self):
        rows = self.rows()
        twins = rows.copy()
        twins[:, 0] += 2700
        rows = np.concatenate((rows, twins))
        index = VectorIndex([rows, rows])
        query = self.query(np.array((183, 216)), 4.6, 1.032)
        match = index.search(query).vector
        best, rival = match.candidates[:2]
        self.assertEqual(match.status, "ambiguous")
        self.assertAlmostEqual(best.score, rival.score)
        refined = LocalRefiner(index).refine(query, best)
        self.assertLessEqual(math.dist((refined.x_cm, refined.y_cm), (best.x_cm, best.y_cm)),
                             MAX_TRANSLATION_CM)
        self.assertGreater(math.dist((refined.x_cm, refined.y_cm), (rival.x_cm, rival.y_cm)), 2400)
        self.assertEqual(index.search(query).vector, match)

    def test_travel_radius_pose_bounds_and_missing_endpoint(self):
        rows = self.rows()
        engine = LocalRefiner(VectorIndex([rows, rows]))
        query = self.query(np.array((420, 155)), 4, 1)
        best = Candidate(80, 150, 0, 0.92, 5, 1)
        refined = engine.refine(query, best)
        displacement = math.dist((refined.x_cm, refined.y_cm), (best.x_cm, best.y_cm))
        self.assertGreater(displacement, 100)
        self.assertLessEqual(displacement, MAX_TRANSLATION_CM)
        self.assertLessEqual(abs(math.remainder(refined.yaw_deg - best.yaw_deg, 360)), MAX_YAW_DEG)
        self.assertLessEqual(abs(refined.scale - best.scale), MAX_SCALE_CHANGE + 1e-12)
        missing = query.vectors.copy()
        missing[-1] = np.nan
        self.assertIs(engine.refine(QuerySequence(query.xy_cm, missing, 7 / 8), best), best)

    def test_trial_with_lost_original_evidence_is_unscorable(self):
        rows = self.rows()
        engine = LocalRefiner(VectorIndex([rows, rows]))
        seed = Candidate(800, 0, 0, 1, 1, 1)
        positions = np.array(((-120, 0), (-90, 0), (-60, 0), (-30, 0), (0, 0)))
        sequence = self.field(positions + (seed.x_cm, seed.y_cm))
        losses = engine._scores(np.array(((0, 0, 0, 0), (150, 0, 0, 0))), seed, positions, sequence)
        self.assertTrue(math.isfinite(losses[0]))
        self.assertTrue(math.isinf(losses[1]))


if __name__ == "__main__":
    unittest.main()
