import json
import math
from dataclasses import replace
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
try:
    from magnetic_distinctiveness import MagneticDistinctiveness, Observation
except ModuleNotFoundError as exc:
    if exc.name != "numpy":
        raise
    MagneticDistinctiveness = None


def rectangle(left, top, right, bottom):
    return [left, top, right, top, right, bottom, left, bottom]


def distinctive_profile(x):
    return 13 + 12 * math.sin(x * .035) + 8 * math.cos(x * .017), 30 + 8 * math.cos(x * .025)


def distorted_profile(x, magnitude):
    v, h = distinctive_profile(x)
    return v + magnitude * math.cos(x / 18), h + magnitude * math.sin(x / 19)


def field_fixture(remote="different"):
    plan = {
        "width": 1000, "height": 800,
        "floorPolygons": [rectangle(0, 50, 1000, 150), rectangle(0, 650, 1000, 750)],
        "mapElementList": [],
    }
    cells, sigma = [], []
    for row in range(16):
        for col in range(20):
            x = (col + .5) * 50
            vertical, horizontal = distinctive_profile(x)
            if row in (1, 2):
                if remote == "flat":
                    vertical, horizontal = 18, 30
            elif row in (13, 14) and remote != "missing":
                if remote in ("repeated", "almost_repeated"):
                    vertical += 6
                    horizontal += 14
                    if remote == "almost_repeated":
                        vertical += .4 * math.cos(x / 11)
                elif remote in ("better", "clearly_better"):
                    vertical, horizontal = distorted_profile(x, 4 if remote == "better" else 8)
                else:
                    vertical, horizontal = 18, 30
            else:
                cells.append(None)
                sigma.append(None)
                continue
            cells.append([round(math.hypot(vertical, horizontal), 3), round(vertical, 3), round(horizontal, 3)])
            sigma.append([1.0, 1.0, 1.0])
    data = {"cellCm": 50, "cols": 20, "rows": 16, "cells": cells, "sigma": sigma}
    return data, plan


def observations(profile=distinctive_profile):
    # Neither translation nor heading agrees with the floor plan.
    return [Observation(i * 600, -120, 900 + i * 50, *profile(x))
            for i, x in enumerate(range(75, 776, 50))]


@unittest.skipIf(MagneticDistinctiveness is None, "magnetic distinctiveness tests require NumPy")
class MagneticDistinctivenessTests(unittest.TestCase):
    def review(self, remote, candidate=(775, 75), rows=None, t=8400, **kwargs):
        reviewer = MagneticDistinctiveness(*field_fixture(remote), **kwargs)
        return reviewer, reviewer.review(t, candidate, observations() if rows is None else rows)

    def test_production_field_shape_and_clear_distinctive_candidate(self):
        reviewer, result = self.review("different")
        self.assertEqual(result["reason"], "distinct")
        self.assertTrue(result["allow"])
        self.assertEqual(result["evidence"], "supports_candidate")
        self.assertEqual(result["path_cm"], 700)
        self.assertLess(result["candidate_error_ut"], .001)
        self.assertGreater(result["remote_distance_cm"], 500)
        self.assertEqual(reviewer.training_summary["covered_cells"], 80)
        self.assertEqual(reviewer.training_summary["median_map_sigma_ut"], 1)
        self.assertGreater(reviewer.training_summary["profiles_with_remote_support"], 0)
        json.dumps([reviewer.training_summary, result], allow_nan=False)

    def test_measurement_age_includes_delay_until_pdr_tick(self):
        rows = [replace(row, measured_ms=row.t_ms - 250) for row in observations()]
        reviewer, result = self.review("different", rows=rows, t=8900)
        self.assertEqual(result["latest_sample_age_ms"], 750)
        self.assertTrue(result["allow"])
        self.assertEqual(reviewer.review(8901, (775, 75), rows)["reason"], "stale_observations")
        # The final measurement at 8150 cannot expose a position until 8400.
        self.assertEqual(reviewer.review(8200, (775, 75), rows)["latest_sample_age_ms"], 650)

    def test_remote_near_repeats_prevent_confirmation(self):
        for style in ("repeated", "almost_repeated"):
            with self.subTest(style=style):
                reviewer, result = self.review(style)
                self.assertFalse(result["allow"])
                self.assertEqual(result["reason"], "remote_ambiguous")
                self.assertEqual(result["evidence"], "remote_ambiguous")
                self.assertGreater(result["remote_distance_cm"], 500)
                self.assertLess(result["remote_error_ut"], 1)
                self.assertGreater(reviewer.training_summary["remote_repeat_share"], .5)

    def test_arbitrary_rotation_of_pdr_frame_preserves_distinctiveness(self):
        reviewer, aligned = self.review("different")
        angle = math.radians(7)
        c, s = math.cos(angle), math.sin(angle)
        rotated = [Observation(o.t_ms, -800 + c * o.x_cm - s * o.y_cm, s * o.x_cm + c * o.y_cm,
                               o.vertical_ut, o.horizontal_ut) for o in observations()]
        result = reviewer.review(8400, (775, 75), rotated)
        self.assertEqual(result["reason"], aligned["reason"])
        self.assertAlmostEqual(result["candidate_error_ut"], aligned["candidate_error_ut"])
        self.assertAlmostEqual(result["remote_error_ut"], aligned["remote_error_ut"])

    def test_remote_better_fit_is_distinct_from_missing_support(self):
        # The proposed route is a close-looking distorted copy of the observed other corridor.
        _, result = self.review("better", rows=observations(lambda x: distorted_profile(x, 4)))
        self.assertEqual(result["reason"], "remote_better_fit")
        self.assertFalse(result["allow"])
        self.assertLess(result["remote_error_ut"], result["candidate_error_ut"])
        field, plan = field_fixture("missing")
        plan["floorPolygons"][0] = rectangle(100, 50, 1000, 150)
        reviewer = MagneticDistinctiveness(field, plan)
        unsupported = reviewer.review(6000, (575, 75), observations()[2:11])
        self.assertEqual(unsupported["reason"], "no_remote_support")
        self.assertEqual(unsupported["evidence"], "insufficient")

    def test_poor_candidate_still_searches_and_requires_absolute_remote_fit(self):
        rows = observations(lambda x: distorted_profile(x, 8))
        _, result = self.review("clearly_better", rows=rows)
        self.assertGreater(result["candidate_error_ut"], 3)
        self.assertLess(result["remote_error_ut"], .001)
        self.assertEqual(result["reason"], "remote_better_fit")
        self.assertEqual(result["evidence"], "remote_better_fit")
        self.assertFalse(result["allow"])

        _, result = self.review("better", rows=observations(lambda x: distorted_profile(x, 10)))
        self.assertGreater(result["remote_error_ut"], 3)
        self.assertGreater(result["candidate_error_ut"] - result["remote_error_ut"], 1.5)
        self.assertEqual(result["reason"], "poor_candidate_fit")
        self.assertEqual(result["evidence"], "insufficient")
        self.assertFalse(result["allow"])

    def test_flat_and_missing_inputs_are_held(self):
        reviewer, flat = self.review("flat", rows=observations(lambda x: (18, 30)))
        self.assertEqual(flat["reason"], "flat_observations")
        self.assertEqual(reviewer.training_summary["flat_share"], 1)
        self.assertEqual(reviewer.review(8400, (775, 75), [])["reason"], "missing_observations")
        self.assertEqual(reviewer.review(9200, (775, 75), observations())["reason"], "stale_observations")
        self.assertEqual(reviewer.review(8400, (775, 75), observations()[-5:])["reason"], "short_walk")

    def test_future_samples_and_missing_span_cannot_confirm(self):
        reviewer, _ = self.review("different")
        all_rows = observations()
        self.assertEqual(reviewer.review(3000, (775, 75), all_rows),
                         reviewer.review(3000, (775, 75), all_rows[:6]))
        self.assertEqual(reviewer.review(3000, (775, 75), all_rows)["reason"], "short_walk")
        self.assertEqual(reviewer.review(8400, (775, 75), all_rows[:9] + all_rows[13:])["reason"], "short_walk")

    def test_search_cap_cannot_be_interpreted_as_distinct(self):
        _, result = self.review("different", max_endpoints=4)
        self.assertFalse(result["allow"])
        self.assertEqual(result["reason"], "search_truncated")
        self.assertTrue(result["search_truncated"])
        self.assertEqual(result["tested_endpoints"], 4)

    def test_wall_blocks_matching_route_and_door_reopens_it(self):
        field, plan = field_fixture("different")
        wall = {"shapeType": "MapWall", "x": 450, "y": 100, "width": 200, "height": 10, "rotation": 90}
        plan["mapElementList"] = [wall]
        result = MagneticDistinctiveness(field, plan).review(8400, (775, 75), observations())
        self.assertEqual(result["reason"], "unsupported_candidate")
        door = dict(wall, shapeType="MapDoor", width=100)
        plan["mapElementList"].append(door)
        result = MagneticDistinctiveness(field, plan).review(8400, (775, 75), observations())
        self.assertEqual(result["reason"], "distinct")

    def test_empty_map_is_valid_but_provides_no_evidence(self):
        field, plan = field_fixture("missing")
        field["cells"] = [None for _ in field["cells"]]
        reviewer = MagneticDistinctiveness(field, plan)
        self.assertEqual(reviewer.training_summary["covered_cells"], 0)
        self.assertIsNone(reviewer.training_summary["remote_repeat_share"])
        self.assertEqual(reviewer.review(8400, (775, 75), observations())["reason"], "unsupported_candidate")

    def test_grid_and_physical_extent_must_agree(self):
        field, plan = field_fixture()
        field["rows"] += 1
        with self.assertRaises(ValueError):
            MagneticDistinctiveness(field, plan)


if __name__ == "__main__":
    unittest.main()
