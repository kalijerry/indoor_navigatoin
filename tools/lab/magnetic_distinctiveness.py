"""Offline, suppress-only magnetic review using an independently searched training field."""

from dataclasses import dataclass
import math

import numpy as np


RIVAL_DISTANCE_CM = 500.0
PROFILE_STEP_CM = 50.0
MIN_PATH_CM = 400.0
WINDOW_PATH_CM = 700.0
MAX_SAMPLE_AGE_MS = 750
MAX_SAMPLE_GAP_MS = 2000
MAX_SPATIAL_GAP_CM = 150.0
MIN_VARIATION_UT = 1.5
MAX_CANDIDATE_ERROR_UT = 3.0
MIN_RIVAL_GAP_UT = 1.5
RIVAL_RATIO = 1.35
MAX_ENDPOINTS = 4096
TRAINING_ENDPOINTS = 384
NON_WALKABLE = frozenset({
    "structure", "column", "shaft", "nonpublic", "opentobelow", "elevator.shaft",
    "mechanical", "electrical", "unenclosedarea.nonpublic", "steps.nonpublic",
})


@dataclass(frozen=True)
class Observation:
    """A gravity-aligned field available at the PDR tick t_ms, possibly measured earlier."""

    t_ms: int
    x_cm: float
    y_cm: float
    vertical_ut: float
    horizontal_ut: float
    measured_ms: int | None = None

    @property
    def sample_ms(self):
        return self.t_ms if self.measured_ms is None else self.measured_ms


def _polygon_mask(x, y, vertices):
    points = np.asarray(vertices, dtype=float).reshape(-1, 2)
    if len(points) < 3 or not np.isfinite(points).all():
        raise ValueError("invalid floor-plan polygon")
    inside = np.zeros_like(x, dtype=bool)
    for (ax, ay), (bx, by) in zip(points, np.roll(points, -1, axis=0), strict=True):
        if ay != by:
            inside ^= ((ay > y) != (by > y)) & (x < ax + (bx - ax) * (y - ay) / (by - ay))
    return inside


def _fixed_shelf(element):
    code = str(element.get("code", ""))
    parts = code.lower().split("-")
    if len(parts) >= 2 and parts[0] == "room":
        return parts[1] != "chair"
    if len(parts) >= 2 and code.startswith("Shelf-") and parts[1].isascii() and parts[1].isdigit():
        zone = int(parts[1])
        return 1 <= zone <= 100 and (zone >= 10 or len(parts[1]) >= 3)
    return False


def _rect_mask(x, y, element, *, margin=0.0, door=False, top_left=False):
    cx, cy, w, h, angle = (float(element.get(key, 0)) for key in ("x", "y", "width", "height", "rotation"))
    if not all(map(math.isfinite, (cx, cy, w, h, angle))) or w <= 0 or h < 0:
        raise ValueError("invalid floor-plan rectangle")
    a = math.radians(angle)
    c, s = math.cos(a), math.sin(a)
    if top_left:
        cx, cy = cx + c * w / 2 - s * h / 2, cy + s * w / 2 + c * h / 2
    if door:
        h = max(h, 80.0)
    return (np.abs((x - cx) * c + (y - cy) * s) <= w / 2 + margin) & (
        np.abs(-(x - cx) * s + (y - cy) * c) <= h / 2 + margin
    )


class _Floor:
    """25 cm floor-plan raster, with segments checked at no more than 12.5 cm spacing."""

    cell_cm = 25.0

    def __init__(self, plan, width, height):
        self.width, self.height = width, height
        xs = np.minimum((np.arange(math.ceil(width / self.cell_cm)) + .5) * self.cell_cm, np.nextafter(width, 0))
        ys = np.minimum((np.arange(math.ceil(height / self.cell_cm)) + .5) * self.cell_cm, np.nextafter(height, 0))
        x, y = np.meshgrid(xs, ys)
        self.labels = np.full(x.shape, -1, dtype=int)
        self.doors = np.zeros(x.shape, dtype=bool)
        allowed = np.zeros(x.shape, dtype=bool)
        units = plan.get("units", [])
        blocked = list(plan.get("obstaclePolygons", []))
        floors = []
        for unit in units:
            if str(unit.get("category", "room")).lower() in NON_WALKABLE:
                blocked.append(unit["polygon"])
            else:
                floors.append(unit["polygon"])
        if not units:
            floors = plan.get("floorPolygons", [])
        for label, vertices in enumerate(floors):
            in_poly = _polygon_mask(x, y, vertices)
            self.labels[in_poly & ~allowed] = label
            allowed |= in_poly

        elements = plan.get("mapElementList", [])
        if not units and not floors:
            crosses = [e for e in elements if e.get("shapeType") == "MapCross"]
            allowed[:] = not crosses
            for e in crosses:
                ax, ay, bx, by = map(float, e["points"][:4])
                dx, dy = bx - ax, by - ay
                length2 = dx * dx + dy * dy
                radius = float(e["lineWidth"]) / 2 + 20
                if length2 > 0 and radius > 0:
                    t = np.clip(((x - ax) * dx + (y - ay) * dy) / length2, 0, 1)
                    allowed |= (x - ax - dx * t) ** 2 + (y - ay - dy * t) ** 2 <= radius ** 2

        wall_count = 0
        for e in elements:
            if e.get("shapeType") == "MapWall":
                allowed &= ~_rect_mask(x, y, e, margin=20.0)
                wall_count += 1
            elif e.get("shapeType") in {"MapDoor", "MapOpening"}:
                self.doors |= _rect_mask(x, y, e, door=True)
        allowed |= self.doors
        for vertices in blocked:
            allowed &= ~_polygon_mask(x, y, vertices)
        for e in elements:
            if e.get("shapeType") == "MapShelf" and _fixed_shelf(e):
                allowed &= ~_rect_mask(x, y, e, margin=15.0, top_left=True) | (
                    self.doors & ~_rect_mask(x, y, e, top_left=True)
                )
        self.allowed = allowed
        self.require_door_at_unit_seam = bool(units and not wall_count)
        self.unobstructed = bool(allowed.all() and not self.require_door_at_unit_seam)

    def _indices(self, points):
        x, y = points[..., 0], points[..., 1]
        inside = (x >= 0) & (x <= self.width) & (y >= 0) & (y <= self.height)
        i = np.clip(np.floor(x / self.cell_cm).astype(int), 0, self.allowed.shape[1] - 1)
        j = np.clip(np.floor(y / self.cell_cm).astype(int), 0, self.allowed.shape[0] - 1)
        return i, j, inside

    def is_walkable(self, points):
        i, j, inside = self._indices(points)
        return inside & self.allowed[j, i]

    def is_clear(self, paths):
        i, j, inside = self._indices(paths)
        clear = (inside & self.allowed[j, i]).all(axis=-1)
        if self.require_door_at_unit_seam:
            labels, doors = self.labels[j, i], self.doors[j, i]
            crossings = labels[..., 1:] != labels[..., :-1]
            clear &= (~crossings | doors[..., 1:] | doors[..., :-1]).all(axis=-1)
        return clear


def _field_grid(values, rows, cols):
    if len(values) != rows * cols:
        raise ValueError("magnetic field array does not match its dimensions")
    return np.array([cell if cell is not None else [math.nan] * 3 for cell in values],
                    dtype=float).reshape(rows, cols, 3)


def _spread(points, limit):
    """Round-robin across increasing 2 m tiles, distributing even a capped search across the floor."""
    if len(points) <= limit:
        return points
    tiles = {}
    for index, (x, y) in enumerate(points):
        tiles.setdefault((int(x // 200), int(y // 200)), []).append(index)
    buckets = sorted(tiles.values(), key=lambda b: b[0])
    if len(buckets) > limit:
        return points[[buckets[i * len(buckets) // limit][0] for i in range(limit)]]
    indices = []
    for layer in range(max(map(len, buckets))):
        eligible = [bucket[layer] for bucket in buckets if layer < len(bucket)]
        remaining = limit - len(indices)
        if len(eligible) >= remaining:
            indices.extend(eligible[i * len(eligible) // remaining] for i in range(remaining))
            break
        indices.extend(eligible)
    return points[indices]


def _transforms(angle_step, scales):
    angles = np.deg2rad(np.arange(0.0, 360.0, angle_step))
    cosine, sine = np.cos(angles), np.sin(angles)
    rotations = np.stack((cosine, sine, -sine, cosine), axis=-1).reshape(-1, 2, 2)
    return np.concatenate([scale * rotations for scale in scales])


def _dense_path(offsets, max_spacing):
    runs = [offsets[:1]]
    for start, end in zip(offsets, offsets[1:]):
        steps = max(1, math.ceil(math.dist(start, end) / max_spacing))
        run = start + np.arange(1, steps + 1)[:, None] / steps * (end - start)
        run[-1] = end
        runs.append(run)
    return np.concatenate(runs)


def _relative_shape(observations):
    offsets = np.array([(row.x_cm, row.y_cm) for row in observations])
    offsets -= offsets[-1].copy()
    dx, dy = offsets[np.argmax((offsets ** 2).sum(axis=-1))]
    length = math.hypot(dx, dy)
    # Phase the heading grid using the longest displacement from the endpoint.
    # An arbitrary rotation of the PDR frame then leaves the search unchanged.
    return offsets @ np.array(((dx, -dy), (dy, dx))) / length


def _window(observations, t_ms):
    """Read a chronological sequence backwards, keeping only the current movement window."""
    selected = []
    path_cm = 0.0
    previous = None
    for row in reversed(observations):
        values = row.x_cm, row.y_cm, row.vertical_ut, row.horizontal_ut
        if (row.t_ms > t_ms or row.sample_ms > row.t_ms
                or not all(map(math.isfinite, values)) or row.horizontal_ut < 0):
            continue
        location = values[:2]
        if previous is not None:
            if row.t_ms >= previous.t_ms or row.sample_ms >= previous.sample_ms:
                continue
            if (previous.t_ms - row.t_ms > MAX_SAMPLE_GAP_MS
                    or previous.sample_ms - row.sample_ms > MAX_SAMPLE_GAP_MS
                    or math.dist(location, (previous.x_cm, previous.y_cm)) > MAX_SPATIAL_GAP_CM):
                break
        previous = row
        if selected:
            distance = math.dist(location, (selected[-1].x_cm, selected[-1].y_cm))
            if distance + 1e-6 < PROFILE_STEP_CM:
                continue
            path_cm += distance
        selected.append(row)
        if path_cm + 1e-6 >= WINDOW_PATH_CM:
            break
    return selected[::-1], path_cm


class MagneticDistinctiveness:
    """Fold-scoped map diagnostics and causal reviews of an existing proposed endpoint."""

    def __init__(self, field, plan, *, max_endpoints=MAX_ENDPOINTS):
        self.cell_cm = float(field["cellCm"])
        self.width, self.height = float(plan["width"]), float(plan["height"])
        if not all(math.isfinite(n) and n > 0 for n in (self.cell_cm, self.width, self.height)):
            raise ValueError("invalid magnetic field or floor-plan dimensions")
        self.rows, self.cols = math.ceil(self.height / self.cell_cm), math.ceil(self.width / self.cell_cm)
        if field["rows"] != self.rows or field["cols"] != self.cols or max_endpoints < 1:
            raise ValueError("magnetic field and floor plan do not share the same grid")

        cells = _field_grid(field["cells"], self.rows, self.cols)
        sigmas = _field_grid(field["sigma"], self.rows, self.cols)
        self.valid = np.isfinite(cells).all(axis=-1) & (sigmas >= 0).all(axis=-1) & np.isfinite(sigmas).all(axis=-1)
        self.values = np.where(self.valid[..., None], cells[..., 1:], 0.0)
        self.sigma = sigmas[..., 1:]
        self.floor = _Floor(plan, self.width, self.height)
        x = np.minimum((np.arange(self.cols) + .5) * self.cell_cm, np.nextafter(self.width, 0))
        y = np.minimum((np.arange(self.rows) + .5) * self.cell_cm, np.nextafter(self.height, 0))
        centers = np.stack(np.meshgrid(x, y), axis=-1)
        walkable = self.floor.is_walkable(centers)
        self.walkable_cells = int(walkable.sum())
        self.endpoints = centers[walkable & self.valid]
        self.max_endpoints = max_endpoints
        self.transforms = _transforms(15, (0.9, 1.0, 1.1))
        self.training_summary = self._summarize_training()

    def _sample(self, points):
        """Production bilinear means, using sigma presence to count a grid cell as supported."""
        x, y = points[..., 0], points[..., 1]
        fx, fy = x / self.cell_cm - .5, y / self.cell_cm - .5
        i, j = np.floor(fx).astype(int), np.floor(fy).astype(int)
        wx, wy = fx - i, fy - j
        sums = np.zeros(points.shape, dtype=float)
        weights = np.zeros(x.shape, dtype=float)
        for di, u in ((0, 1 - wx), (1, wx)):
            for dj, v in ((0, 1 - wy), (1, wy)):
                col = np.clip(i + di, 0, self.cols - 1)
                row = np.clip(j + dj, 0, self.rows - 1)
                weight = u * v * self.valid[row, col]
                sums += self.values[row, col] * weight[..., None]
                weights += weight
        support = (weights >= .25) & (x >= 0) & (x <= self.width) & (y >= 0) & (y <= self.height)
        return sums / np.where(support, weights, 1)[..., None], support

    def _profiles(self, endpoints):
        # Fixed straight, directed 5 m paths give a descriptive training-map alias proxy.
        offsets = np.stack((np.arange(-500., 1., PROFILE_STEP_CM), np.zeros(11)), axis=-1)
        rotations = _transforms(45, (1.0,))
        shapes = offsets @ rotations
        traces = endpoints[:, None, None, :] + shapes
        values, supported = self._sample(traces)
        available = supported.all(axis=-1)
        e, r = np.nonzero(available)
        dense = _dense_path(offsets, self.floor.cell_cm * .5) @ rotations
        clear = self.floor.is_clear(endpoints[e, None, :] + dense[r])
        values = values[e[clear], r[clear]]
        centered = values - values.mean(axis=1, keepdims=True)
        return endpoints[e[clear]], centered.reshape(len(values), len(offsets) * 2)

    def _summarize_training(self):
        endpoints = _spread(self.endpoints, TRAINING_ENDPOINTS)
        center, _ = self._sample(self.endpoints)
        offsets = np.array([(x, y) for x in (-100, 0, 100) for y in (-100, 0, 100) if x or y])
        neighbors = self.endpoints[:, None, :] + offsets
        values, valid = self._sample(neighbors)
        valid &= self.floor.is_clear(self.endpoints[:, None, None, :] + offsets[None, :, None, :] *
                                     np.linspace(0, 1, 13)[None, None, :, None])
        counts = valid.sum(axis=1)
        contrast = np.sqrt(np.mean((values - center[:, None, :]) ** 2, axis=-1))
        contrast /= np.linalg.norm(offsets, axis=-1) / 100
        averages = (contrast * valid).sum(axis=1) / np.maximum(counts, 1)
        averages = averages[counts >= 2]
        e, signatures = self._profiles(endpoints)
        n = len(signatures)
        remote_best = np.full(n, np.inf)
        power = (signatures ** 2).sum(axis=1)
        for start in range(0, n, 64):
            stop = min(start + 64, n)
            remote = ((e[start:stop, None, :] - e) ** 2).sum(axis=-1) > RIVAL_DISTANCE_CM ** 2
            squared = power[start:stop, None] + power - 2 * np.einsum("ik,jk->ij", signatures[start:stop], signatures)
            remote_best[start:stop] = np.sqrt(np.maximum(np.where(remote, squared, np.inf).min(axis=1), 0) /
                                             signatures.shape[1])
        supported = np.isfinite(remote_best)
        sigma = self.sigma[self.valid]
        return {
            "covered_cells": len(self.endpoints), "walkable_cells": self.walkable_cells,
            "coverage": len(self.endpoints) / self.walkable_cells if self.walkable_cells else None,
            "median_map_sigma_ut": float(np.median(sigma)) if len(sigma) else None,
            "contrast_sample_count": len(averages),
            "median_local_contrast_ut": float(np.median(averages)) if len(averages) else None,
            "flat_share": float((averages < 2).mean()) if len(averages) else None,
            "profile_path_cm": 500, "profile_count": n,
            "profiles_with_remote_support": int(supported.sum()),
            "median_remote_profile_error_ut": float(np.median(remote_best[supported])) if supported.any() else None,
            "remote_repeat_share": float((remote_best[supported] <= MIN_RIVAL_GAP_UT).mean()) if supported.any() else None,
            "profile_search_truncated": len(endpoints) < len(self.endpoints),
        }

    def _scores(self, endpoints, shapes, dense, observed, *, require_variation=False):
        """Best score for each endpoint, sharing a fixed translation and scale lattice."""
        best = np.full(len(endpoints), np.inf)
        required = math.ceil(.8 * len(observed))
        checkpoints = shapes[:, [0, len(observed) // 4, len(observed) // 2, 3 * len(observed) // 4, -1]]
        for start in range(0, len(endpoints), 96):
            batch = endpoints[start:start + 96]
            # Use necessary walkability checks before the more expensive magnetic interpolation.
            coarse_positions = batch[:, None, None, :] + checkpoints
            e, r = np.nonzero(self.floor.is_walkable(coarse_positions).all(axis=-1))
            positions = batch[e, None, :] + shapes[r]
            if self.floor.unobstructed:
                # An unobstructed rectangle is convex, so only the original vertices need checking.
                clear = self.floor.is_walkable(positions).all(axis=-1)
                e, r, positions = e[clear], r[clear], positions[clear]
            mapped, support = self._sample(positions)
            viable = (support.sum(axis=-1) >= required) & support[:, 0] & support[:, -1]
            e, r = e[viable], r[viable]
            mapped, support = mapped[viable], support[viable, :, None]
            if not self.floor.unobstructed:
                clear = self.floor.is_clear(batch[e, None, :] + dense[r])
                e, mapped, support = e[clear], mapped[clear], support[clear]
            counts = support.sum(axis=1)
            residual = mapped - observed
            centered = residual - (residual * support).sum(axis=1, keepdims=True) / counts[:, None, :]
            error = np.sqrt((centered ** 2 * support).sum(axis=(1, 2)) / (2 * counts[:, 0]))
            if require_variation:
                field_delta = mapped - (mapped * support).sum(axis=1, keepdims=True) / counts[:, None, :]
                local_var = (field_delta ** 2 * support).sum(axis=(1, 2)) / (2 * counts[:, 0])
                error[local_var < MIN_VARIATION_UT ** 2] = np.inf
            np.minimum.at(best[start:start + len(batch)], e, error)
        return best

    def review(self, t_ms, candidate_cm, observations):
        """Review a single existing endpoint. Observations are chronological and may include future rows."""
        result = {
            "allow": False, "status": "held", "reason": "missing_observations", "evidence": "insufficient",
            "sample_count": 0, "path_cm": 0.0,
            "latest_sample_age_ms": None, "candidate_error_ut": None, "remote_error_ut": None,
            "remote_distance_cm": None, "search_truncated": False, "tested_endpoints": 0,
            "feasible_remote_endpoints": 0,
        }
        selected, path_cm = _window(observations, t_ms)
        if not selected:
            return result
        age = t_ms - selected[-1].sample_ms
        result.update(sample_count=len(selected), path_cm=path_cm, latest_sample_age_ms=age)
        if age > MAX_SAMPLE_AGE_MS:
            return dict(result, reason="stale_observations")
        if path_cm + 1e-6 < MIN_PATH_CM or len(selected) < 6:
            return dict(result, reason="short_walk")
        observed = np.array([(row.vertical_ut, row.horizontal_ut) for row in selected])
        if np.sqrt(np.var(observed, axis=0).mean()) < MIN_VARIATION_UT:
            return dict(result, reason="flat_observations")

        candidate = np.asarray(candidate_cm, dtype=float)
        if candidate.shape != (2,) or not (0 <= candidate[0] <= self.width and 0 <= candidate[1] <= self.height):
            return dict(result, reason="unsupported_candidate")
        offsets = _relative_shape(selected)
        shapes = offsets @ self.transforms
        dense = _dense_path(offsets, self.floor.cell_cm / (2 * 1.1)) @ self.transforms
        local = float(self._scores(candidate[None, :], shapes, dense, observed, require_variation=True)[0])
        if not math.isfinite(local):
            return dict(result, reason="unsupported_candidate")
        result["candidate_error_ut"] = local

        distance = np.linalg.norm(self.endpoints - candidate, axis=-1)
        remote = self.endpoints[distance > RIVAL_DISTANCE_CM]
        tested = _spread(remote, self.max_endpoints)
        truncated = len(tested) < len(remote)
        errors = self._scores(tested, shapes, dense, observed)
        count = int(np.isfinite(errors).sum())
        result.update(search_truncated=truncated, tested_endpoints=len(tested), feasible_remote_endpoints=count)
        if count:
            index = int(np.argmin(errors))
            result.update(remote_error_ut=float(errors[index]), remote_distance_cm=math.dist(candidate, tested[index]))
            remote_error = result["remote_error_ut"]
            if remote_error <= MAX_CANDIDATE_ERROR_UT and local > max(remote_error + MIN_RIVAL_GAP_UT,
                                                                     remote_error * RIVAL_RATIO):
                result["evidence"] = "remote_better_fit"
            elif local <= MAX_CANDIDATE_ERROR_UT and remote_error <= max(local + MIN_RIVAL_GAP_UT,
                                                                         local * RIVAL_RATIO):
                result["evidence"] = "remote_ambiguous"
        if truncated:
            return dict(result, reason="search_truncated")
        if result["evidence"] == "remote_better_fit":
            return dict(result, reason="remote_better_fit")
        if local > MAX_CANDIDATE_ERROR_UT:
            return dict(result, reason="poor_candidate_fit")
        if not count:
            return dict(result, reason="no_remote_support")
        if result["evidence"] == "remote_ambiguous":
            return dict(result, reason="remote_ambiguous")
        return dict(result, allow=True, status="supported", reason="distinct", evidence="supports_candidate")
