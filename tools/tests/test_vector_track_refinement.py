import math
from pathlib import Path
import sys
import unittest

try:
    import numpy as np
except ModuleNotFoundError as exc:
    if exc.name != "numpy":
        raise
    raise unittest.SkipTest("numpy is needed for registered vector track refinement") from exc

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
from blind_vector_sequence import Candidate, QuerySequence
from vector_track_refinement import LOCAL_RADIUS_CM, TrackRefiner


class TrackRefinerTests(unittest.TestCase):
    @staticmethod
    def samples(distance):
        # A U-shaped registered route. Both 90-degree corners are explicit
        # so the effect of omitting a magnetic observation is measurable.
        x = np.where(distance <= 300, distance, np.where(distance <= 600, 300, 900 - distance))
        y = np.clip(distance - 300, 0, 300)
        bx = 17 + 0.024 * distance + 4 * np.sin(distance / 51)
        by = 7 + 0.01 * distance + 3 * np.cos(distance / 67)
        bz = 38 + 7 * np.sin(distance / 112)
        return np.column_stack((x, y, bx, by, bz))

    @classmethod
    def independent_tracks(cls, distance=None, directions=(1, 1, 1)):
        if distance is None:
            distance = np.arange(0, 1041, 20)
        rows = cls.samples(distance)
        # Independently registered surveys agree to within a few centimetres.
        adjustments = ((0, 0, 0, 0, 0), (2, -1, 0.1, -0.1, 0.1), (-2, 1, -0.1, 0.1, -0.1))
        return [(rows + change)[::direction] for change, direction in zip(adjustments, directions)]

    @classmethod
    def query(cls, yaw, reverse=False, lost_corner=False):
        distances = np.array([140, 220, 300, 380, 500, 600, 680, 760])
        if reverse:
            distances = distances[::-1]
        observations = cls.samples(distances)
        radians = math.radians(yaw)
        c, s = math.cos(radians), math.sin(radians)
        local = np.array(((c, -s), (s, c)))
        xy = observations[:, :2] @ local + (45, 321)
        vectors = np.column_stack((observations[:, 2:4] @ local, observations[:, 4]))
        if lost_corner:
            vectors[np.flatnonzero(distances == 600)[0]] = np.nan
        coverage = float(np.isfinite(vectors).all(axis=1).mean())
        truth = observations[-1, :2]
        seed = Candidate(float(truth[0] + 75), float(truth[1] - 69), yaw, 1.15, 4.2, coverage)
        return QuerySequence(xy, vectors, coverage), seed, truth

    def test_forward_reverse_and_mixed_surveys_agree_at_nonzero_heading(self):
        for directions, reverse, yaw in [
            ((1, 1, 1), False, 37),
            ((-1, -1, -1), False, 37),
            ((-1, 1, -1), True, 327),
        ]:
            with self.subTest(directions=directions, reverse=reverse, yaw=yaw):
                engine = TrackRefiner([[trace] for trace in self.independent_tracks(directions=directions)])
                query, seed, truth = self.query(yaw, reverse=reverse)
                refined = engine.refine(query, seed)
                self.assertLess(math.dist((refined.x_cm, refined.y_cm), truth), 4)
                self.assertLessEqual(math.dist((refined.x_cm, refined.y_cm), (seed.x_cm, seed.y_cm)),
                                     LOCAL_RADIUS_CM)
                self.assertEqual((refined.yaw_deg, refined.scale, refined.score, refined.coverage),
                                 (seed.yaw_deg, seed.scale, seed.score, seed.coverage))

    def test_missing_corner_field_keeps_complete_travelled_path(self):
        engine = TrackRefiner([[trace] for trace in self.independent_tracks()])
        query, seed, truth = self.query(37, lost_corner=True)
        refined = engine.refine(query, seed)
        self.assertEqual(query.coverage, 7 / 8)
        self.assertLess(math.dist((refined.x_cm, refined.y_cm), truth), 4)
        self.assertEqual(refined.coverage, seed.coverage)

    def test_large_survey_gap_cannot_join_two_insufficient_fragments(self):
        distance = np.r_[np.arange(0, 501, 20), np.arange(560, 1041, 20)]
        broken = TrackRefiner([[trace] for trace in self.independent_tracks(distance)])
        full = TrackRefiner([[trace] for trace in self.independent_tracks()])
        query, seed, truth = self.query(37)
        self.assertIs(broken.refine(query, seed), seed)
        refined = full.refine(query, seed)
        self.assertLess(math.dist((refined.x_cm, refined.y_cm), truth), 4)

    def test_fragments_from_one_session_count_as_one_vote(self):
        traces = self.independent_tracks()
        query, seed, _ = self.query(37)
        self.assertIs(TrackRefiner([traces]).refine(query, seed), seed)

    def test_endpoint_motion_stays_in_coarse_neighborhood(self):
        engine = TrackRefiner([[trace] for trace in self.independent_tracks()])
        query, seed, truth = self.query(37)
        outside = Candidate(float(truth[0] - 190), float(truth[1]), seed.yaw_deg,
                            seed.scale, seed.score, seed.coverage)
        refined = engine.refine(query, outside)
        result_xy = (refined.x_cm, refined.y_cm)
        self.assertLessEqual(math.dist(result_xy, (outside.x_cm, outside.y_cm)), LOCAL_RADIUS_CM)
        self.assertGreaterEqual(math.dist(result_xy, truth), 190 - LOCAL_RADIUS_CM)

    def test_missing_last_field_cannot_be_refined_from_prefix(self):
        engine = TrackRefiner([[trace] for trace in self.independent_tracks()])
        query, seed, _ = self.query(37)
        fields = query.vectors.copy()
        fields[-1] = np.nan
        self.assertIs(engine.refine(QuerySequence(query.xy_cm, fields, 7 / 8), seed), seed)

    def test_flat_path_is_not_shifted_towards_first_recorded_sample(self):
        x = np.arange(0, 2401, 10)
        line = np.column_stack((x, np.tile([100, 12, 27, 40], (len(x), 1))))
        seed = Candidate(1200, 100, 0, 1, 0, 1)
        query = QuerySequence(line[:51:5, :2], line[:51:5, 2:], 1)
        for track in (line, line[::-1]):
            self.assertIs(TrackRefiner([[track], [track]]).refine(query, seed), seed)

    def test_identical_fields_in_two_translated_fragments_do_not_break_ties_by_order(self):
        traces = self.independent_tracks()
        query, seed, _ = self.query(37)
        paired = [[track, track + [75, 0, 0, 0, 0]] for track in traces]
        for order in (1, -1):
            model = TrackRefiner([fragments[::order] for fragments in paired])
            self.assertIs(model.refine(query, seed), seed)


if __name__ == "__main__":
    unittest.main()
