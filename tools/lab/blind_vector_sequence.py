"""Camera-off magnetic sequence retrieval in the Fusion PDR coordinate convention.

Position is in centimetres, magnetic field in microtesla and gyro in radians per
second. Training fields use the survey camera frame. Query fields use only
calibrated magnetometer, measured up, and relative gyroscope rotation.
"""

from bisect import bisect_right
from dataclasses import dataclass
import math
from operator import attrgetter

import numpy as np


PLAUSIBLE_FIELD_UT = (15.0, 90.0)
MIN_QUERY_POINTS = 5
MIN_PATH_CM = 200.0
MIN_COVERAGE = 0.8


def _tuple(values, size):
    if values is None or len(values) != size or not all(math.isfinite(v) for v in values):
        return None
    return tuple(values)


def _dot(a, b):
    return sum(x * y for x, y in zip(a, b))


def _cross(a, b):
    ax, ay, az = a
    bx, by, bz = b
    return ay * bz - az * by, az * bx - ax * bz, ax * by - ay * bx


def _unit(vector):
    norm = math.hypot(*vector)
    return tuple(v / norm for v in vector) if math.isfinite(norm) and norm > 1e-8 else None


def _field(mag_xyz):
    v = _tuple(mag_xyz, 3)
    lo, hi = PLAUSIBLE_FIELD_UT
    return v if v is not None and lo <= math.hypot(*v) <= hi else None


def training_vector(mag_xyz, up_xyz, camera_xyzw, phi_rad):
    """Apply SurveyMagneticVectors.swift to one bias-corrected training sample."""
    field = _field(mag_xyz)
    up = _tuple(up_xyz, 3)
    q = _tuple(camera_xyzw, 4)
    if field is None or up is None or q is None or not math.isfinite(phi_rad):
        return None
    up = _unit(up)
    norm = math.hypot(*q)
    if up is None or abs(norm - 1) > 0.05:
        return None
    qx, qy, qz, qw = (v / norm for v in q)
    imag = (qx, qy, qz)

    def world_xyz(device):
        x, y, z = device
        camera = (-y, x, z)
        first = _cross(imag, camera)
        second = _cross(imag, first)
        return tuple(a + 2 * (qw * b + c) for a, b, c in zip(camera, first, second))

    if world_xyz(up)[1] < math.cos(math.pi / 12):
        return None
    x, vertical, y = world_xyz(field)
    c, s = math.cos(phi_rad), math.sin(phi_rad)
    return c * x - s * y, s * x + c * y, vertical


def _horizontal(vector, up):
    projection = _dot(vector, up)
    return tuple(v - projection * u for v, u in zip(vector, up))


def _transport(vector, previous_gyro, gyro, dt):
    # A world-fixed axis moves by the inverse of the body gyro increment.
    increment = tuple(-0.5 * dt * (a + b) for a, b in zip(previous_gyro, gyro))
    angle = math.hypot(*increment)
    if angle < 1e-9:
        return vector
    first = _cross(increment, vector)
    second = _cross(increment, first)
    linear = math.sin(angle) / angle
    quadratic = 2 * (math.sin(angle / 2) / angle) ** 2
    return tuple(v + linear * a + quadratic * b for v, a, b in zip(vector, first, second))


@dataclass(frozen=True)
class LocalVectorSample:
    t_ms: int
    bx: float
    by: float
    bz: float
    segment: int


class LocalVectorStream:
    """Causal horizontal frame tied to the initial Fusion heading zero.

    Fusion projects a positive, physical counterclockwise gyro turn to local
    +x when starting along +y. Hence +x here is up cross forward. The resulting
    left-handed axes also match the survey's ARKit world order (x, z, y).
    """

    def __init__(self, *, max_imu_gap_ms=150):
        if max_imu_gap_ms <= 0:
            raise ValueError("max_imu_gap_ms must be positive")
        self.max_imu_gap_ms = max_imu_gap_ms
        self._last_time = None
        self._last_gyro = None
        self._forward = None
        self._segment = 0

    def update(self, t_ms, up_xyz, gyro_xyz, mag_xyz):
        """Consume a strictly newer sample, including rows without a magnetic field."""
        if not math.isfinite(t_ms) or (self._last_time is not None and t_ms <= self._last_time):
            return None
        elapsed = t_ms - self._last_time if self._last_time is not None else 0
        self._last_time = t_ms
        up_values = _tuple(up_xyz, 3)
        up = _unit(up_values) if up_values is not None else None
        gyro = _tuple(gyro_xyz, 3)
        if up is None or gyro is None:
            self._last_gyro = None
            return None

        forward = self._forward
        if forward is not None:
            if self._last_gyro is None or elapsed > self.max_imu_gap_ms:
                self._segment += 1
            else:
                forward = _transport(forward, self._last_gyro, gyro, elapsed / 1000)
            forward = _unit(_horizontal(forward, up))
        if forward is None:
            if self._forward is not None:
                self._segment += 1
            # A seeded Fusion heading initially represents device +y. If its
            # projection is too short for the startup switch to compensate,
            # heading zero represents Fusion's upright forward axis, device -z.
            projected_y = _horizontal((0.0, 1.0, 0.0), up)
            forward = _unit(projected_y) if math.hypot(*projected_y) > 0.2 else None
            if forward is None:
                forward = _unit(_horizontal((0.0, 0.0, -1.0), up))
        self._forward = forward
        self._last_gyro = gyro
        field = _field(mag_xyz)
        if field is None:
            return None
        left = _cross(up, forward)
        return LocalVectorSample(t_ms, _dot(field, left), _dot(field, forward), _dot(field, up), self._segment)


@dataclass(frozen=True)
class QuerySequence:
    xy_cm: np.ndarray
    vectors: np.ndarray
    coverage: float
    distance_cm: float = 0.0
    reason: str | None = None


def query_sequence(local_samples, pdr_steps, *, max_gap_ms=450, max_pdr_gap_ms=2000,
                   min_spacing_cm=50.0, max_points=24, max_length_cm=1100.0):
    """Select a recent spatially sampled PDR window ending at its last update.

    Magnetic samples are looked up at or before each selected PDR timestamp.
    A magnetic hole is retained in the coverage denominator.
    """
    if (min(max_gap_ms, max_pdr_gap_ms, min_spacing_cm, max_length_cm) <= 0
            or max_points < MIN_QUERY_POINTS):
        raise ValueError("invalid query sampling limits")
    steps = np.asarray(pdr_steps, dtype=float)
    if not steps.size:
        return QuerySequence(np.empty((0, 2)), np.empty((0, 3)), 0, reason="no_pdr")
    if steps.ndim != 2 or steps.shape[1] != 3 or not np.isfinite(steps).all():
        raise ValueError("expected finite (t_ms, x_cm, y_cm) PDR rows")
    if np.any(np.diff(steps[:, 0]) <= 0):
        raise ValueError("PDR timestamps must strictly increase")

    kept = [len(steps) - 1]
    distance = 0.0
    pdr_gap = False
    for i in range(len(steps) - 2, -1, -1):
        if steps[i + 1, 0] - steps[i, 0] > max_pdr_gap_ms:
            pdr_gap = True
            break
        distance += math.dist(steps[i, 1:], steps[i + 1, 1:])
        if distance > max_length_cm:
            break
        if math.dist(steps[i, 1:], steps[kept[-1], 1:]) >= min_spacing_cm:
            kept.append(i)
        if len(kept) == max_points:
            break

    selected = steps[kept[::-1]]
    distance = float(np.linalg.norm(np.diff(steps[kept[-1]:, 1:], axis=0), axis=1).sum())
    xy = selected[:, 1:] - selected[-1, 1:]
    fields = np.full((len(selected), 3), np.nan)
    segments = set()
    previous_sample = -1
    sample_time = attrgetter("t_ms")
    for i, t_ms in enumerate(selected[:, 0]):
        at = bisect_right(local_samples, t_ms, lo=previous_sample + 1, key=sample_time) - 1
        if at <= previous_sample:
            continue
        sample = local_samples[at]
        if t_ms - sample.t_ms <= max_gap_ms:
            fields[i] = (sample.bx, sample.by, sample.bz)
            segments.add(sample.segment)
            previous_sample = at

    count = int(np.isfinite(fields).all(axis=1).sum())
    coverage = count / len(selected)
    reason = None
    if len(segments) > 1:
        reason = "imu_gap"
    elif len(selected) < MIN_QUERY_POINTS or distance < MIN_PATH_CM:
        reason = "pdr_gap" if pdr_gap else "short_pdr"
    elif not np.isfinite(fields[-1]).all():
        reason = "missing_endpoint_magnetic"
    elif count < MIN_QUERY_POINTS or coverage < MIN_COVERAGE:
        reason = "missing_magnetic"
    return QuerySequence(xy, fields, coverage, distance, reason)


@dataclass(frozen=True)
class Candidate:
    x_cm: float
    y_cm: float
    yaw_deg: float
    scale: float
    score: float
    coverage: float


@dataclass(frozen=True)
class MatchResult:
    status: str
    candidates: tuple[Candidate, ...] = ()
    reason: str | None = None


@dataclass(frozen=True)
class SearchResult:
    vector: MatchResult
    scalar: MatchResult


class VectorIndex:
    """A training-only spatial index of session-balanced vector and scalar cells."""

    def __init__(self, sessions, *, cell_cm=100.0, min_sessions=2):
        if not math.isfinite(cell_cm) or cell_cm <= 0 or min_sessions < 1:
            raise ValueError("invalid map grid limits")
        cells = {}
        for session in sessions:
            data = np.asarray(session, dtype=float)
            if not data.size:
                continue
            if data.ndim != 2 or data.shape[1] != 5:
                raise ValueError("expected (x_cm, y_cm, bx, by, bz) training rows")
            data = data[np.isfinite(data).all(axis=1)]
            if not len(data):
                continue
            # Average duplicates within each acquisition, then count each
            # independent acquisition once. Keep scalar magnitude independent
            # of vector cancellation across samples or sessions.
            xy = np.floor(data[:, :2] / cell_cm).astype(np.int64)
            unique, inverse, counts = np.unique(xy, axis=0, return_inverse=True, return_counts=True)
            fields = np.column_stack((data, np.linalg.norm(data[:, 2:], axis=1)))
            pooled = np.zeros((len(unique), fields.shape[1]))
            np.add.at(pooled, inverse, fields)
            for key, mean in zip(map(tuple, unique), pooled / counts[:, None]):
                cells.setdefault(key, []).append(mean)

        supported = [np.mean(rows, axis=0) for _, rows in sorted(cells.items()) if len(rows) >= min_sessions]
        aggregate = np.asarray(supported, dtype=float).reshape(-1, 6)
        self.endpoints = aggregate[:, :2]
        self.fields = aggregate[:, 2:]
        self.cell_count = len(self.endpoints)
        self._resolution_cm = cell_cm / 4
        if self.cell_count:
            self._build_lookup(cell_cm)

    def _build_lookup(self, cell_cm):
        # Store the nearest measured centroid with a bounded lookup radius.
        # A finer lookup grid prevents a floor-to-cell boundary from abruptly
        # dropping a candidate just beside a measured centreline.
        centers = self.endpoints / self._resolution_cm
        base = np.floor(centers).astype(np.int64)
        axis = np.arange(-3, 4)
        dx, dy = np.meshgrid(axis, axis)
        offsets = np.column_stack((dx.ravel(), dy.ravel()))
        subcells = base[:, None, :] + offsets
        distances = np.square(subcells + 0.5 - centers[:, None, :]).sum(axis=2)
        anchor, probe = np.nonzero(distances <= (0.75 * cell_cm / self._resolution_cm) ** 2)
        subcells = subcells[anchor, probe]
        self._origin = subcells.min(axis=0)
        self._size = subcells.max(axis=0) - self._origin + 1
        indices = subcells - self._origin
        keys = indices[:, 1] * self._size[0] + indices[:, 0]
        order = np.lexsort((anchor, distances[anchor, probe], keys))
        self._keys, first = np.unique(keys[order], return_index=True)
        self._anchors = anchor[order[first]]
        self._dense = None
        if math.prod(self._size) <= 500_000:
            self._dense = np.full(math.prod(self._size), -1, dtype=np.int32)
            self._dense[self._keys] = self._anchors

    def _sample(self, xy):
        indices = np.floor(xy / self._resolution_cm).astype(np.int64) - self._origin
        inside = ((indices >= 0) & (indices < self._size)).all(axis=2)
        keys = indices[..., 1] * self._size[0] + indices[..., 0]
        if self._dense is not None:
            anchor = self._dense[np.where(inside, keys, 0)]
            inside &= anchor >= 0
        else:
            i = np.minimum(np.searchsorted(self._keys, keys), len(self._keys) - 1)
            inside &= self._keys[i] == keys
            anchor = self._anchors[i]
        return self.fields[np.where(inside, anchor, 0)], inside

    def search(self, query, *, scales=(0.85, 1.0, 1.15), yaw_step_deg=15, top_k=5,
               rival_distance_cm=300.0, min_gap_ut=0.5, max_fit_ut=6.0):
        """Search identical endpoint, yaw, scale and coverage grids for both arms."""
        scales = tuple(scales)
        if (not scales or any(not math.isfinite(s) or s <= 0 for s in scales)
                or not 0 < yaw_step_deg <= 360 or top_k < 1 or rival_distance_cm <= 0
                or min_gap_ut < 0 or max_fit_ut <= 0):
            raise ValueError("invalid search limits")
        xy = np.asarray(query.xy_cm, dtype=float)
        observed = np.asarray(query.vectors, dtype=float)
        if xy.ndim != 2 or xy.shape[1] != 2 or observed.shape != (len(xy), 3):
            raise ValueError("invalid query array shapes")
        obs_valid = np.isfinite(observed).all(axis=1)
        required = max(MIN_QUERY_POINTS, math.ceil(MIN_COVERAGE * len(xy)))
        reason = query.reason
        if reason is None and len(xy) and not obs_valid[-1]:
            reason = "missing_endpoint_magnetic"
        if reason or not np.isfinite(xy).all() or obs_valid.sum() < required:
            insufficient = MatchResult("insufficient_query", reason=reason or "missing_magnetic")
            return SearchResult(insufficient, insufficient)
        if not self.cell_count:
            empty = MatchResult("no_candidate", reason="no_supported_map_cells")
            return SearchResult(empty, empty)

        xy = xy - xy[-1]
        observed = np.where(obs_valid[:, None], observed, 0)
        scalars = np.linalg.norm(observed, axis=1)
        scores = np.full((2, self.cell_count), np.inf)
        poses = np.zeros((2, self.cell_count, 3))
        for yaw in np.arange(0.0, 360.0, yaw_step_deg):
            radians = math.radians(yaw)
            c, s = math.cos(radians), math.sin(radians)
            rotation = np.array([[c, s], [-s, c]])
            rotated_xy = xy @ rotation
            fields = np.column_stack((observed[:, :2] @ rotation, observed[:, 2], scalars))
            for scale in scales:
                locations = self.endpoints[:, None, :] + scale * rotated_xy
                expected, mapped = self._sample(locations)
                valid = mapped & obs_valid
                count = valid.sum(axis=1)
                supported = count >= required
                if not supported.any():
                    continue
                usable = np.flatnonzero(supported)
                residual = expected[usable] - fields
                squares = np.square(residual)
                per_axis = (squares * valid[usable, :, None]).sum(axis=1) / count[usable, None]
                coverage = count[usable] / len(xy)
                loss = np.sqrt(np.stack((per_axis[:, :3].mean(axis=1), per_axis[:, 3])))
                loss += 3.0 * (1 - coverage)
                for arm in range(2):
                    better = loss[arm] < scores[arm, usable]
                    updated = usable[better]
                    scores[arm, updated] = loss[arm, better]
                    poses[arm, updated, 0] = yaw
                    poses[arm, updated, 1] = scale
                    poses[arm, updated, 2] = coverage[better]
        return SearchResult(*(
            self._decision(score, pose, top_k, rival_distance_cm, min_gap_ut, max_fit_ut)
            for score, pose in zip(scores, poses)
        ))

    def _decision(self, score, pose, top_k, rival_distance_cm, min_gap_ut, max_fit_ut):
        candidates = []
        for at in np.argsort(score, kind="stable"):
            if not math.isfinite(score[at]):
                break
            x, y = self.endpoints[at]
            if any(math.hypot(x - a.x_cm, y - a.y_cm) < rival_distance_cm for a in candidates):
                continue
            yaw, scale, coverage = pose[at]
            candidates.append(Candidate(float(x), float(y), float(yaw), float(scale),
                                        float(score[at]), float(coverage)))
            if len(candidates) >= max(2, top_k):
                break
        if not candidates:
            return MatchResult("no_candidate", reason="map_coverage")
        best = candidates[0].score
        if best > max_fit_ut:
            status = "poor_fit"
        elif len(candidates) == 1:
            status = "no_rival"
        elif candidates[1].score - best <= max(min_gap_ut, 0.25 * best):
            status = "ambiguous"
        else:
            status = "unique"
        return MatchResult(status, tuple(candidates[:top_k]))
