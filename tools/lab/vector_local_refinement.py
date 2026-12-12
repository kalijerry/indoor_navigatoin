"""Bounded refinement of an existing three-axis sequence match.

The coarse match owns the emission decision and the reported score and
coverage. Local refinement changes only the pose of that same hypothesis.
"""

from dataclasses import replace
from itertools import product
import math

import numpy as np

from blind_vector_sequence import MIN_COVERAGE, MIN_QUERY_POINTS


MAX_TRANSLATION_CM = 150.0
MAX_YAW_DEG = 7.5
MAX_SCALE_CHANGE = 0.075
_SCORE_TOLERANCE_UT = 1e-6


def _kernel(distance):
    """Compact Wendland weights as a function of normalized distance."""
    return np.maximum(1 - distance, 0) ** 4 * (4 * distance + 1)


def _offsets(radius, step):
    translation = range(-radius, radius + 1)
    orientation = (-1, 0, 1)
    return np.array(list(product(translation, translation, orientation, orientation))) * step


_STAGES = (
    _offsets(2, (75.0, 75.0, 7.5, 0.075)),
    _offsets(1, (35.0, 35.0, 3.75, 0.0375)),
    _offsets(1, (15.0, 15.0, 1.75, 0.0175)),
    _offsets(1, (6.0, 6.0, 0.7, 0.007)),
    _offsets(1, (2.0, 2.0, 0.3, 0.003)),
)
_NEIGHBORS = np.array(list(product(range(-2, 3), repeat=2)))


def _rotations(yaw_deg):
    radians = np.deg2rad(yaw_deg)
    c, s = np.cos(radians), np.sin(radians)
    return np.stack((c, s, -s, c), axis=-1).reshape(-1, 2, 2)


class LocalRefiner:
    def __init__(self, index):
        self._index = index
        self._centers = index.endpoints
        self._vectors = index.fields[:, :3]
        self._cell_cm = 4 * index._resolution_cm
        if not self._index.cell_count:
            return

        # One centroid per training grid cell. Sparse lookup avoids allocating
        # a dense floor rectangle and bounds each continuous sample to 25 nodes.
        keys = np.floor(self._centers / self._cell_cm).astype(np.int64)
        self._origin = keys.min(axis=0)
        self._size = keys.max(axis=0) - self._origin + 1
        keys -= self._origin
        packed = keys[:, 0] + keys[:, 1] * self._size[0]
        self._order = np.argsort(packed)
        self._keys = packed[self._order]

        # Local affine trends account for irregular centroid spacing. The
        # small ridge keeps the unobserved transverse slope small on a line.
        delta = (self._centers[None, :, :] - self._centers[:, None, :]) / self._cell_cm
        weight = _kernel(np.linalg.norm(delta, axis=2) / 2.0)
        differences = self._vectors[None, :, :] - self._vectors[:, None, :]
        lhs = np.einsum("ij,ija,ijb->iab", weight, delta, delta)
        rhs = np.einsum("ij,ija,ijb->iab", weight, delta, differences)
        self._slopes = np.linalg.solve(lhs + 0.03 * np.eye(2), rhs)

    def _sample(self, xy):
        grid = np.floor(xy / self._cell_cm).astype(np.int64) - self._origin
        grid = grid[..., None, :] + _NEIGHBORS
        inside = ((grid >= 0) & (grid < self._size)).all(axis=-1)
        packed = grid[..., 0] + grid[..., 1] * self._size[0]
        at = np.minimum(np.searchsorted(self._keys, packed), len(self._keys) - 1)
        present = inside & (self._keys[at] == packed)
        nodes = self._order[at]
        delta = (xy[..., None, :] - self._centers[nodes]) / self._cell_cm
        squared = np.square(delta).sum(axis=-1)
        nearest = np.min(np.where(present, squared, np.inf), axis=-1)
        supported = nearest <= 0.75 ** 2

        # Modified Shepard interpolation is smooth between irregular centers,
        # reproduces a measured center, and uses no field beyond 1.5 cells.
        weight = _kernel(np.sqrt(squared) / 1.5) / np.maximum(squared, 1e-20)
        weight *= present
        exact = present & (squared <= 1e-20)
        weight = np.where(exact.any(axis=-1, keepdims=True), exact, weight)
        prediction = self._vectors[nodes] + np.einsum("...a,...ab->...b", delta, self._slopes[nodes])
        normalization = weight.sum(axis=-1, keepdims=True)
        field = (weight[..., None] * prediction).sum(axis=-2) / np.maximum(normalization, 1e-20)
        return field, supported

    def _scores(self, offsets, seed, xy, observed):
        rotations = _rotations(seed.yaw_deg + offsets[:, 2])
        scales = seed.scale + offsets[:, 3]
        endpoints = offsets[:, :2] + (seed.x_cm, seed.y_cm)
        positions = endpoints[:, None, :] + scales[:, None, None] * (xy @ rotations)
        expected, supported = self._sample(positions)
        horizontal = observed[:, :2] @ rotations
        residual = expected - np.concatenate((horizontal,
                                              np.broadcast_to(observed[:, 2:], horizontal.shape[:-1] + (1,))),
                                             axis=-1)
        scores = np.sqrt(np.square(residual).mean(axis=(1, 2)))
        return np.where(supported.all(axis=1), scores, np.inf)

    def refine(self, query, best):
        """Refine only the seed's pose using identical evidence on every trial."""
        if best is None or query is None or query.reason or not self._index.cell_count:
            return best
        xy = np.asarray(query.xy_cm, dtype=float)
        observed = np.asarray(query.vectors, dtype=float)
        if (xy.ndim != 2 or xy.shape[1] != 2 or observed.shape != (len(xy), 3)
                or len(xy) < MIN_QUERY_POINTS or not np.isfinite(xy).all()
                or not np.isfinite(observed[-1]).all()
                or not all(map(math.isfinite, (best.x_cm, best.y_cm, best.yaw_deg, best.scale, best.score)))
                or best.scale <= 0):
            return best

        # Use the real last PDR sample as endpoint, independent of the spacing
        # or the translation of the input sequence. Score on the frozen seed's
        # support mask so a trial cannot improve by dropping an awkward point.
        xy = xy - xy[-1]
        radians = math.radians(best.yaw_deg)
        c, s = math.cos(radians), math.sin(radians)
        rotation = np.array(((c, s), (-s, c)))
        seed_locations = (xy @ rotation) * best.scale + (best.x_cm, best.y_cm)
        _, mapped = self._index._sample(seed_locations[None, :, :])
        mask = mapped[0] & np.isfinite(observed).all(axis=1)
        minimum = max(MIN_QUERY_POINTS, math.ceil(MIN_COVERAGE * len(mask)))
        if (not mask[-1] or mask.sum() < minimum
                or not math.isclose(mask.mean(), best.coverage, abs_tol=1e-12)):
            return best
        xy = xy[mask]
        observed = observed[mask]
        offset = np.zeros(4)
        seed_score = self._scores(offset[None, :], best, xy, observed)[0]
        if not math.isfinite(seed_score):
            return best

        score = seed_score
        for stage in _STAGES:
            candidates = offset + stage
            admissible = ((np.linalg.norm(candidates[:, :2], axis=1) <= MAX_TRANSLATION_CM)
                          & (np.abs(candidates[:, 2]) <= MAX_YAW_DEG)
                          & (np.abs(candidates[:, 3]) <= MAX_SCALE_CHANGE)
                          & (best.scale + candidates[:, 3] > 0))
            candidates = candidates[admissible]
            scores = self._scores(candidates, best, xy, observed)
            tied = scores <= scores.min() + _SCORE_TOLERANCE_UT
            options = candidates[tied]
            pose_change = options / (MAX_TRANSLATION_CM, MAX_TRANSLATION_CM, MAX_YAW_DEG, MAX_SCALE_CHANGE)
            chosen = np.square(pose_change).sum(axis=1).argmin()
            offset, score = options[chosen], scores[tied][chosen]

        if score >= seed_score - _SCORE_TOLERANCE_UT:
            return best
        dx, dy, yaw, scale = map(float, offset)
        return replace(best, x_cm=best.x_cm + dx, y_cm=best.y_cm + dy,
                       yaw_deg=(best.yaw_deg + yaw) % 360, scale=best.scale + scale)
