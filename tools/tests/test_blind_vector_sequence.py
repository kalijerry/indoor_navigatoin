import math
from pathlib import Path
import sys
import unittest

try:
    import numpy as np
except ModuleNotFoundError as exc:
    if exc.name != "numpy":
        raise
    raise unittest.SkipTest("numpy is needed for blind vector sequence retrieval") from exc

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
from blind_vector_sequence import (
    LocalVectorSample,
    LocalVectorStream,
    QuerySequence,
    VectorIndex,
    query_sequence,
    training_vector,
)


class TrainingFrameTests(unittest.TestCase):
    def test_camera_axes_registration_and_gravity_check(self):
        theta = math.radians(90)
        q = (0.0, math.sin(theta / 2), 0.0, math.cos(theta / 2))
        # Device up +x maps into ARKit up +y. Camera yaw first sends the
        # device's horizontal components to ARKit +x and +z.
        v = training_vector((30, 11, 19), (9.81, 0, 0), q, theta)
        np.testing.assert_allclose(v, (-11, 19, 30), atol=1e-12)
        np.testing.assert_allclose(v, training_vector((30, 11, 19), (1, 0, 0),
                                                       tuple(-a for a in q), theta))
        self.assertIsNone(training_vector((30, 11, 19), (0, 1, 0), q, theta))
        self.assertIsNone(training_vector((30, 11, 19), (1, 0, 0), (0, 0, 0, 0.8), theta))
        self.assertIsNone(training_vector((0, 0, 0), (1, 0, 0), q, theta))


class QueryFrameTests(unittest.TestCase):
    def test_both_yaw_signs_keep_same_world_field(self):
        field = (13.0, 18.0, 39.0)
        for sign in [-1, 1]:
            with self.subTest(sign=sign):
                stream = LocalVectorStream()
                rate = sign * math.pi / 2
                samples = []
                for ms in range(0, 1001, 50):
                    theta = rate * ms / 1000
                    c, s = math.cos(theta), math.sin(theta)
                    body = (c * field[0] + s * field[1], -s * field[0] + c * field[1], field[2])
                    row = stream.update(ms, (0, 0, 9.81), (0, 0, rate), body if ms % 250 == 0 else None)
                    if row is not None:
                        samples.append(row)
                self.assertEqual(len(samples), 5)
                for sample in samples:
                    np.testing.assert_allclose((sample.bx, sample.by, sample.bz),
                                               (-field[0], field[1], field[2]), atol=1e-12)
                # The physical counterclockwise turn moves Fusion PDR toward +x.
                steps = [(250 * i, 100 * sign * i, 100 * min(i, 1)) for i in range(5)]
                q = query_sequence(samples, steps)
                self.assertIsNone(q.reason)
                self.assertEqual(math.copysign(1, -q.xy_cm[0, 0]), sign)

    def test_roll_and_pitch_transport_with_measured_up(self):
        stream = LocalVectorStream()
        rate = math.pi / 2
        for ms in range(0, 1001, 50):
            a = rate * ms / 1000
            c, s = math.cos(a), math.sin(a)
            sample = stream.update(ms, (0, s, c), (rate, 0, 0),
                                   (13, 18 * c + 39 * s, -18 * s + 39 * c))
            np.testing.assert_allclose((sample.bx, sample.by, sample.bz), (-13, 18, 39), atol=1e-12)

    def test_uses_causal_samples_and_preserves_missing_points(self):
        pdr = [(i * 500, 300 + i * 60, -100) for i in range(7)]
        samples = [LocalVectorSample(t - 10, 10, 15, 42, 0) for i, (t, _, _) in enumerate(pdr) if i != 6]
        q = query_sequence(samples, pdr)
        future = LocalVectorSample(3001, -40, 10, 40, 0)
        extended = query_sequence(samples + [future], pdr)
        np.testing.assert_equal(q.vectors, extended.vectors)
        np.testing.assert_equal(q.xy_cm[-1], (0, 0))
        self.assertTrue(np.isnan(q.vectors[-1]).all())
        self.assertEqual(q.coverage, 6 / 7)
        self.assertEqual(q.reason, "missing_endpoint_magnetic")
        self.assertEqual(VectorIndex([]).search(q).vector.reason, "missing_endpoint_magnetic")
        q = query_sequence([s for s in samples if s.t_ms != 990] +
                           [LocalVectorSample(2999, 10, 15, 42, 0)], pdr)
        self.assertTrue(np.isnan(q.vectors[2]).all())
        self.assertIsNone(q.reason)
        self.assertEqual(q.coverage, 6 / 7)
        self.assertEqual(query_sequence(samples[2:] + [LocalVectorSample(2999, 10, 15, 42, 0)],
                                        pdr).reason, "missing_magnetic")

    def test_stationary_short_path_and_sensor_gap_are_detected(self):
        stream = LocalVectorStream()
        samples = []
        for ms in [0, 100, 200, 300, 400, 500, 600, 1000, 1100, 1200, 1300, 1400, 1500]:
            samples.append(stream.update(ms, (0, 0, 1), (0, 0, 0), (13, 18, 39)))
        steps = [(ms, 0, ms / 3) for ms in [0, 200, 400, 600, 1000, 1200, 1400]]
        self.assertEqual(query_sequence(samples, steps).reason, "imu_gap")
        self.assertEqual(query_sequence(samples, [(t, 0, 0) for t, _, _ in steps]).reason, "short_pdr")
        self.assertEqual(query_sequence(samples, [(0, 0, 0), (2500, 0, 100), (3000, 0, 200)]).reason,
                         "pdr_gap")


class VectorIndexTests(unittest.TestCase):
    def setUp(self):
        self.xy = np.array([
            [20, 20], [20, 120], [20, 220], [20, 320], [120, 320],
            [220, 320], [320, 320], [320, 420], [320, 520],
        ])
        self.vectors = np.array([
            [11, 4, 42], [12, -4, 39], [18, 5, 42], [1, 8, 41], [-10, 7, 41],
            [11, 13, 40], [20, 5, 39], [13, -5, 42], [21, 2, 46],
        ])
        self.trained = np.column_stack((self.xy, self.vectors))

    def test_session_means_have_equal_weight_and_support(self):
        first = np.repeat(self.trained[:1], 100, axis=0)
        second = self.trained.copy()
        second[0, 2] += 6
        index = VectorIndex([first, second])
        self.assertEqual(index.cell_count, 1)
        self.assertEqual(index.fields[0, 0], self.trained[0, 2] + 3)

    def test_common_pose_rotates_geometry_and_field_with_scale(self):
        copied = self.trained.copy()
        copied[:, 0] += 1200
        copied[:, 2] *= -1
        training = np.r_[self.trained, copied]
        index = VectorIndex([training, training])
        relative = self.xy - self.xy[-1]
        for yaw in [90, 270]:
            with self.subTest(yaw=yaw):
                a = math.radians(yaw)
                c, s = math.cos(a), math.sin(a)
                local = np.array([[c, -s], [s, c]])
                vectors = np.column_stack((self.vectors[:, :2] @ local, self.vectors[:, 2]))
                q = QuerySequence(relative @ local / 1.2, vectors, 1)
                result = index.search(q, scales=(0.7, 1.2), yaw_step_deg=15)
                self.assertEqual(result.vector.status, "unique")
                best = result.vector.candidates[0]
                self.assertEqual((best.x_cm, best.y_cm), tuple(self.xy[-1]))
                self.assertEqual((best.yaw_deg, best.scale), (yaw, 1.2))
                self.assertAlmostEqual(best.score, 0)
                self.assertEqual(best.coverage, 1)
                self.assertEqual(result.scalar.status, "ambiguous")
                self.assertGreaterEqual(len(result.scalar.candidates), 2)

    def test_flat_field_distant_twins_remain_ambiguous(self):
        trained = self.trained.copy()
        trained[:, 2:] = (13, 18, 39)
        other = trained.copy()
        other[:, 0] -= 1200
        all_rows = np.r_[trained, other]
        index = VectorIndex([all_rows, all_rows])
        q = QuerySequence(self.xy - self.xy[-1], trained[:, 2:], 1)
        result = index.search(q, scales=(1,), yaw_step_deg=90, top_k=1)
        for arm in (result.vector, result.scalar):
            self.assertEqual(arm.status, "ambiguous")
            self.assertEqual(len(arm.candidates), 1)
            self.assertAlmostEqual(arm.candidates[0].score, 0)

    def test_search_cannot_mirror_the_query_path(self):
        index = VectorIndex([self.trained, self.trained], cell_cm=70)
        mirrored = (self.xy - self.xy[-1]) * (-1, 1)
        mag = self.vectors * (-1, 1, 1)
        q = QuerySequence(mirrored, mag, 1)
        result = index.search(q, scales=(1,), yaw_step_deg=15)
        self.assertNotEqual(result.vector.status, "unique")
        self.assertTrue(all(a.score > 0.1 for a in result.vector.candidates))

    def test_spatial_coverage_applies_to_both_comparisons(self):
        train = self.trained[:6]
        index = VectorIndex([train, train], cell_cm=70)
        q = QuerySequence(self.xy - self.xy[-1], self.vectors, 1)
        result = index.search(q, scales=(1,), yaw_step_deg=90)
        self.assertEqual(result.vector.status, "no_candidate")
        self.assertEqual(result.scalar, result.vector)

    def test_endpoint_is_required_even_with_eight_valid_prefix_points(self):
        index = VectorIndex([self.trained, self.trained])
        vectors = self.vectors.astype(float)
        vectors[-1] = np.nan
        q = QuerySequence(self.xy - self.xy[-1], vectors, 8 / 9)
        result = index.search(q)
        self.assertEqual(result.vector.status, "insufficient_query")
        self.assertEqual(result.vector.reason, "missing_endpoint_magnetic")
        self.assertEqual(result.scalar, result.vector)


if __name__ == "__main__":
    unittest.main()
