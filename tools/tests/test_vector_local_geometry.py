import math
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
try:
    import numpy as np
    from blind_vector_sequence import Candidate, QuerySequence
    from vector_local_geometry import LocalGeometry
except ModuleNotFoundError as exc:
    if exc.name != "numpy":
        raise
    LocalGeometry = None


def rectangle(left, top, right, bottom):
    return [left, top, right, top, right, bottom, left, bottom]


def wall(*, thickness=3):
    return {"shapeType": "MapWall", "x": 150, "y": 125, "width": 250, "height": thickness, "rotation": 90}


def door():
    return {"shapeType": "MapDoor", "x": 150, "y": 76, "width": 46, "height": 3, "rotation": 90}


def plan(*elements):
    return {"width": 300, "height": 250, "mapElementList": elements}


def candidate(x, y, yaw=0, scale=1):
    return Candidate(x, y, yaw, scale, score=2, coverage=1)


def query(*points):
    return QuerySequence(np.asarray(points).reshape(-1, 2), np.zeros((len(points), 3)), coverage=1)


@unittest.skipIf(LocalGeometry is None, "local geometry tests require NumPy")
class LocalGeometryTests(unittest.TestCase):
    def test_correction_cannot_cross_a_narrow_wall_in_either_direction(self):
        floor = LocalGeometry(plan(wall()))
        a, b = (100, 125), (200, 125)
        self.assertFalse(floor.allows_correction(a, b))
        self.assertFalse(floor.allows_correction(b, a))
        self.assertFalse(floor.allows(query((0, 0)), candidate(*a), candidate(*b)))

    def test_door_opens_wall_without_admitting_space_past_jamb(self):
        floor = LocalGeometry(plan(wall(), door()))
        for a, b in [((100, 95), (200, 95)), ((200, 95), (100, 95))]:
            self.assertTrue(floor.allows_correction(a, b))
        for a, b in [((100, 99.5), (200, 99.5)), ((200, 99.5), (100, 99.5))]:
            self.assertFalse(floor.allows_correction(a, b))

    def test_single_wall_contact_is_not_covered_by_a_later_opening(self):
        floor = LocalGeometry(plan(wall(thickness=0), door()))
        a, b = (100, 100.0), (200, 98.8)
        # The floor raster sees the door cell; physically the ray only enters
        # the door opening after crossing the zero-thickness wall.
        self.assertTrue(floor._walkable_segment(a, b))
        self.assertFalse(floor.allows_correction(a, b))
        self.assertFalse(floor.allows_correction(b, a))

    def test_same_endpoint_still_checks_rotated_polyline_for_wall_crossings(self):
        floor = LocalGeometry(plan(wall()))
        samples = query((20, 50), (100, 50))
        original = candidate(200, 125, yaw=90)
        self.assertTrue(floor.allows(samples, original, original))
        self.assertFalse(floor.allows(samples, original, candidate(200, 125, yaw=0)))

    def test_middle_of_loop_is_checked_when_start_and_end_match(self):
        floor = LocalGeometry(plan(wall()))
        samples = query((0, 0), (-100, -35), (-100, 35), (0, 0))
        end = candidate(200, 125)
        self.assertFalse(floor.allows(samples, end, end))

    def test_positive_and_negative_yaw_with_reversed_physical_path(self):
        horizontal_wall = dict(wall(), x=150, y=125, rotation=0)
        floor = LocalGeometry(plan(horizontal_wall))
        samples = query((20, 50), (100, 50))
        forward = candidate(200, 165, yaw=90)
        backward = candidate(200, 85, yaw=-90)
        self.assertFalse(floor.allows(samples, forward, forward))
        self.assertFalse(floor.allows(samples, backward, backward))

        open_floor = LocalGeometry(plan())
        self.assertTrue(open_floor.allows(samples, forward, forward))
        self.assertTrue(open_floor.allows(samples, backward, backward))

    def test_corner_contact_cannot_cut_across_a_concave_floor(self):
        geometry = plan()
        geometry["floorPolygons"] = [[0, 0, 125, 0, 125, 125, 300, 125, 300, 250, 0, 250]]
        floor = LocalGeometry(geometry)
        a, b = (100, 100), (150, 150)
        self.assertFalse(floor.allows_correction(a, b))
        self.assertFalse(floor.allows_correction(b, a))
        self.assertTrue(floor.allows_correction((100, 150), (150, 150)))

    def test_fixed_shelf_and_blocked_polygons_stop_midsegment_crossings(self):
        shelf = {"shapeType": "MapShelf", "code": "Room-cabinet-1", "x": 146, "y": 110,
                 "width": 8, "height": 30, "rotation": 0}
        floor = LocalGeometry(plan(shelf))
        samples = query((-100, 0), (0, 0))
        end = candidate(200, 125)
        self.assertFalse(floor.allows(samples, end, end))
        chair = LocalGeometry(plan(dict(shelf, code="Room-chair-1")))
        self.assertTrue(chair.allows(samples, end, end))
        obstruction = plan()
        obstruction["obstaclePolygons"] = [rectangle(145, 110, 155, 140)]
        floor_with_obstacle = LocalGeometry(obstruction)
        self.assertFalse(floor_with_obstacle.allows(samples, end, end))
        self.assertFalse(floor_with_obstacle.allows_correction((150, 125), (150, 125)))
        pillar = dict(shelf, shapeType="MapPillar", height=10, y=120)
        self.assertFalse(LocalGeometry(plan(pillar)).allows(samples, end, end))

    def test_adjacent_units_require_an_opening_without_explicit_walls(self):
        geometry = plan()
        geometry["units"] = [
            {"category": "room", "polygon": rectangle(0, 0, 150, 250)},
            {"category": "walkway", "polygon": rectangle(150, 0, 300, 250)},
        ]
        a, b = (100, 95), (200, 95)
        self.assertFalse(LocalGeometry(geometry).allows_correction(a, b))
        geometry["mapElementList"] = [dict(door(), shapeType="MapOpening")]
        self.assertTrue(LocalGeometry(geometry).allows_correction(a, b))

    def test_correction_and_projected_vertices_must_be_within_map(self):
        floor = LocalGeometry(plan())
        a, b = candidate(200, 100), candidate(250, 100, scale=2)
        self.assertTrue(floor.allows_correction((200, 100), (250, 100)))
        self.assertFalse(floor.allows_correction((200, 100), (301, 100)))
        self.assertFalse(floor.allows_correction((math.nan, 100), (250, 100)))
        self.assertFalse(floor.allows(query((0, 0), (140, 0)), a, b))
        self.assertFalse(floor.allows(query(), a, b))

    def test_correction_with_no_movement_still_checks_position(self):
        floor = LocalGeometry(plan(wall()))
        self.assertTrue(floor.allows_correction((100, 125), (100, 125)))
        self.assertFalse(floor.allows_correction((150, 125), (150, 125)))


if __name__ == "__main__":
    unittest.main()
