"""Floor-plan feasibility for a proposed local refinement of a magnetic sequence."""

from dataclasses import dataclass
import math

import numpy as np

from magnetic_distinctiveness import NON_WALKABLE, _Floor


class _LocalFloor(_Floor):
    cell_cm = 12.5


@dataclass(frozen=True)
class _Rectangle:
    x: float
    y: float
    c: float
    s: float
    half_width: float
    half_depth: float

    @classmethod
    def from_map(cls, element, *, door=False):
        width = float(element["width"])
        depth = float(element.get("height", 0))
        angle = math.radians(float(element.get("rotation", 0)))
        return cls(float(element.get("x", 0)), float(element.get("y", 0)),
                   math.cos(angle), math.sin(angle), width / 2, max(depth, 80 if door else 0) / 2)

    def bounds(self):
        dx = abs(self.c) * self.half_width + abs(self.s) * self.half_depth
        dy = abs(self.s) * self.half_width + abs(self.c) * self.half_depth
        return (self.x - dx, self.y - dy), (self.x + dx, self.y + dy)

    def intersection(self, a, b):
        """Parameter interval in which a closed segment occupies this rectangle."""
        ax, ay = a[0] - self.x, a[1] - self.y
        bx, by = b[0] - self.x, b[1] - self.y
        lo, hi = 0.0, 1.0
        for start, end, half in (
            (ax * self.c + ay * self.s, bx * self.c + by * self.s, self.half_width),
            (-ax * self.s + ay * self.c, -bx * self.s + by * self.c, self.half_depth),
        ):
            delta = end - start
            if abs(delta) <= 1e-9:
                if abs(start) > half + 1e-9:
                    return None
                continue
            enter, leave = sorted(((-half - start) / delta, (half - start) / delta))
            lo, hi = max(lo, enter), min(hi, leave)
            if lo > hi + 1e-9:
                return None
        return lo, hi


def _overlaps(starts, ends, bounds):
    lo, hi = np.minimum(starts, ends), np.maximum(starts, ends)
    box_lo, box_hi = bounds[:, 0], bounds[:, 1]
    possible = ((lo[:, None] <= box_hi + 1e-9) & (hi[:, None] >= box_lo - 1e-9)).all(axis=2)
    return zip(*np.nonzero(possible))


def _side(a, b, p):
    return (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0])


def _hits_polygon(a, b, vertices):
    inside = False
    for c, d in zip(vertices, vertices[1:] + vertices[:1]):
        if ((c[1] > a[1]) != (d[1] > a[1])
                and a[0] < c[0] + (d[0] - c[0]) * (a[1] - c[1]) / (d[1] - c[1])):
            inside = not inside
        if any(max(a[k], b[k]) < min(c[k], d[k]) - 1e-9 or max(c[k], d[k]) < min(a[k], b[k]) - 1e-9
               for k in (0, 1)):
            continue
        first = _side(a, b, c), _side(a, b, d)
        second = _side(c, d, a), _side(c, d, b)
        if min(first) <= 1e-9 and max(first) >= -1e-9 and min(second) <= 1e-9 and max(second) >= -1e-9:
            return True
    return inside


def _pillar_points(e):
    x, y, width, depth = (float(e[key]) for key in ("x", "y", "width", "height"))
    radians = math.radians(float(e.get("rotation", 0)))
    c, s = math.cos(radians), math.sin(radians)
    return [(x + c * u - s * v, y + s * u + c * v)
            for u, v in ((0, 0), (width, 0), (width, depth), (0, depth))]


class LocalGeometry:
    """Check the endpoint correction and entire refined PDR polyline against the floor plan."""

    def __init__(self, plan):
        self.width, self.height = float(plan["width"]), float(plan["height"])
        if not all(math.isfinite(v) and v > 0 for v in (self.width, self.height)):
            raise ValueError("invalid floor-plan extent")
        self._floor = _LocalFloor(plan, self.width, self.height)
        elements = plan.get("mapElementList", [])
        self._walls = [_Rectangle.from_map(e) for e in elements if e.get("shapeType") == "MapWall"]
        self._doors = [_Rectangle.from_map(e, door=True) for e in elements
                       if e.get("shapeType") in {"MapDoor", "MapOpening"}]
        self._wall_bounds = np.asarray([wall.bounds() for wall in self._walls])
        blocked = list(plan.get("obstaclePolygons", []))
        blocked.extend(u["polygon"] for u in plan.get("units", [])
                       if str(u.get("category", "room")).lower() in NON_WALKABLE)
        self._obstacles = [list(np.asarray(p, dtype=float).reshape(-1, 2)) for p in blocked]
        self._obstacles.extend(_pillar_points(e) for e in elements if e.get("shapeType") == "MapPillar"
                               and float(e.get("width", 0)) > 0 and float(e.get("height", 0)) > 0)
        self._obstacle_bounds = np.asarray([(np.min(p, axis=0), np.max(p, axis=0)) for p in self._obstacles])

    def _cell(self, x, y):
        rows, cols = self._floor.allowed.shape
        cell = self._floor.cell_cm
        return min(int(x / cell), cols - 1), min(int(y / cell), rows - 1)

    def _walkable_segment(self, a, b):
        """Traverse each crossed cell, including both side cells on a diagonal corner."""
        # Give both travel directions identical corner and boundary decisions.
        if (a[0], a[1]) > (b[0], b[1]):
            a, b = b, a
        ax, ay = a
        bx, by = b
        i, j = self._cell(ax, ay)
        end_i, end_j = self._cell(bx, by)
        floor = self._floor
        if not floor.allowed[j, i]:
            return False
        step_j = 1 if end_j > j else -1
        dx, dy = bx - ax, abs(by - ay)
        while (i, j) != (end_i, end_j):
            old_i, old_j = i, j
            if i == end_i:
                j += step_j
            elif j == end_j:
                i += 1
            else:
                x_product = ((i + 1) * floor.cell_cm - ax) * dy
                y_product = abs((j + (step_j > 0)) * floor.cell_cm - ay) * dx
                if math.isclose(x_product, y_product, rel_tol=1e-12, abs_tol=1e-8):
                    if not (floor.allowed[j, i + 1] and floor.allowed[j + step_j, i]):
                        return False
                    i += 1
                    j += step_j
                elif x_product < y_product:
                    i += 1
                else:
                    j += step_j
            if not floor.allowed[j, i]:
                return False
            if (floor.require_door_at_unit_seam and floor.labels[old_j, old_i] != floor.labels[j, i]
                    and not (floor.doors[old_j, old_i] or floor.doors[j, i])):
                return False
        return True

    def _wall_crossings_clear(self, starts, ends):
        if not self._walls:
            return True
        # Raster cells can straddle door jambs. Verify physical wall intersections
        # against the exact door widths even if the raster admits the segment.
        for segment, wall in _overlaps(starts, ends, self._wall_bounds):
            a, b = starts[segment], ends[segment]
            occupied = self._walls[wall].intersection(a, b)
            if occupied is None:
                continue
            begin, end = occupied
            openings = sorted(span for door in self._doors if (span := door.intersection(a, b)) is not None)
            # Adjacent opening shapes can jointly cover one wall crossing.
            covered = False
            for lo, hi in openings:
                if lo > begin + 1e-9:
                    break
                if hi >= begin - 1e-9:
                    if hi >= end - 1e-9:
                        covered = True
                        break
                    begin = hi
            if not covered:
                return False
        return True

    def _in_bounds(self, points):
        bounds = (self.width, self.height)
        return bool(((points >= 0) & (points <= bounds)).all())

    def _segments_clear(self, starts, ends):
        if not self._floor.unobstructed and not all(self._walkable_segment(a, b) for a, b in zip(starts, ends)):
            return False
        if self._obstacles and any(_hits_polygon(starts[i], ends[i], self._obstacles[j])
                                   for i, j in _overlaps(starts, ends, self._obstacle_bounds)):
            return False
        return self._wall_crossings_clear(starts, ends)

    def allows_correction(self, start_xy, end_xy):
        """Check a single proposed displacement in the floor-plan frame."""
        points = np.asarray((start_xy, end_xy), dtype=float)
        return points.shape == (2, 2) and self._in_bounds(points) and self._segments_clear(points[:1], points[1:])

    def allows(self, query, original, refined):
        """Use only the query's PDR positions and the two candidate poses."""
        xy = np.asarray(query.xy_cm, dtype=float)
        if xy.ndim != 2 or xy.shape[1] != 2 or not len(xy) or not np.isfinite(xy).all():
            return False
        prior = (original.x_cm, original.y_cm)
        end = (refined.x_cm, refined.y_cm)
        if not all(map(math.isfinite, (*prior, *end, refined.yaw_deg, refined.scale))) or refined.scale <= 0:
            return False
        yaw = math.radians(refined.yaw_deg)
        c, s = math.cos(yaw), math.sin(yaw)
        rotation = np.array(((c, s), (-s, c)))
        with np.errstate(over="ignore", invalid="ignore"):
            refined_path = end + refined.scale * ((xy - xy[-1]) @ rotation)
        starts = np.vstack((prior, refined_path[:-1]))
        ends = np.vstack((end, refined_path[1:]))
        return self._in_bounds(starts) and self._in_bounds(ends) and self._segments_clear(starts, ends)
