"""Local three-axis alignment to registered survey traces, with one vote per survey.

The coarse candidate fixes the remote hypothesis, yaw and confidence. The local
fit can translate its endpoint but cannot promote a poor fit to a unique fix.
"""

from dataclasses import dataclass, replace
import math

import numpy as np

from blind_vector_sequence import MIN_COVERAGE, MIN_PATH_CM, MIN_QUERY_POINTS

LOCAL_RADIUS_CM = 150.
MAX_SAMPLE_STEP_CM = 45.  # registered 10 Hz samples, at most one skipped sample
SCALES = np.array([.85, 1., 1.15, -.85, -1., -1.15])
SHAPE_CM_PER_UT = 25.
LOSS_SCALE_UT = 6.  # same scale as the coarse fit gate, not a calibrated probability
TIE_UT = 1e-6


@dataclass(frozen=True)
class _Trace:
    distance: np.ndarray
    samples: np.ndarray

    def vote(self, seed, walked, positions, fields):
        # Search both directions. Resample along the measured path, never
        # extrapolate beyond a break or choose an easier subset of the query.
        indices = np.flatnonzero(np.linalg.norm(self.samples[:, :2] - seed, axis=1) <= LOCAL_RADIUS_CM)
        if not len(indices):
            return None
        indices = np.repeat(indices, len(SCALES))
        scales = np.tile(SCALES, len(indices) // len(SCALES))
        targets = self.distance[indices, None] + scales[:, None] * walked
        supported = (targets[:, 0] >= 0) & (targets[:, 0] <= self.distance[-1])
        if not supported.any():
            return None
        targets = targets[supported]
        scales = np.abs(scales[supported])
        data = np.stack([np.interp(targets, self.distance, axis) for axis in self.samples.T], axis=-1)
        shape = data[:, :, :2] - data[:, -1:, :2] - scales[:, None, None] * positions
        shape_rms = np.sqrt(np.square(shape).sum(axis=2).mean(axis=1))
        error = data[:, :, 2:] - fields
        # Balance absolute field and variation. Subtracting a window mean
        # alone would make translated, nearly flat sequences look identical.
        raw = np.sqrt(np.square(error).mean(axis=(1, 2)))
        centered = np.sqrt(np.square(error - error.mean(axis=1, keepdims=True)).mean(axis=(1, 2)))
        loss = .5 * (raw + centered) + shape_rms / SHAPE_CM_PER_UT
        minimum = float(loss.min())
        tied = data[loss <= minimum + TIE_UT, -1, :2]
        # Keep a tie visible across fragments. Otherwise the survey's file
        # order would choose the endpoint in a flat or repeating corridor.
        return minimum, tied


def _traces(tracks):
    for track in tracks:
        data = np.asarray(track, dtype=float)
        if not data.size:
            continue
        if data.ndim != 2 or data.shape[1] != 5 or not np.isfinite(data).all():
            raise ValueError("expected finite registered (x, y, bx, by, bz) samples")
        step = np.linalg.norm(np.diff(data[:, :2], axis=0), axis=1)
        for part in np.split(data, 1 + np.flatnonzero(step > MAX_SAMPLE_STEP_CM)):
            distance = np.r_[0., np.cumsum(np.linalg.norm(np.diff(part[:, :2], axis=0), axis=1))]
            if distance[-1] < MIN_PATH_CM:
                continue
            # Linear interpolation requires strictly increasing abscissae.
            keep = np.r_[True, np.diff(distance) > 0]
            yield _Trace(distance[keep], part[keep])


class TrackRefiner:
    def __init__(self, sessions):
        self._sessions = [list(_traces(tracks)) for tracks in sessions]

    def refine(self, query, best):
        """Return the unmodified seed unless at least two independent surveys support a fit."""
        if (best is None or query is None or query.reason
                or not all(math.isfinite(x) for x in (best.x_cm, best.y_cm, best.yaw_deg))):
            return best
        positions = np.asarray(query.xy_cm, dtype=float)
        fields = np.asarray(query.vectors, dtype=float)
        if (positions.ndim != 2 or len(positions) < MIN_QUERY_POINTS or positions.shape != (len(positions), 2)
                or fields.shape != (len(positions), 3) or not np.isfinite(positions).all()
                or not np.isfinite(fields[-1]).all()):
            return best
        valid = np.isfinite(fields).all(axis=1)
        if valid.sum() < max(MIN_QUERY_POINTS, math.ceil(MIN_COVERAGE * len(valid))):
            return best
        # Retain the travelled distance through magnetic holes.
        steps = np.linalg.norm(np.diff(positions, axis=0), axis=1)
        walked = np.r_[np.cumsum(steps[::-1])[::-1], 0.]
        if walked[0] < MIN_PATH_CM:
            return best
        angle = math.radians(best.yaw_deg)
        c, s = math.cos(angle), math.sin(angle)
        rotation = np.array([[c, s], [-s, c]])
        points = (positions[valid] - positions[-1]) @ rotation
        vectors = np.column_stack((fields[valid, :2] @ rotation, fields[valid, 2]))
        if np.max(np.ptp(vectors, axis=0)) <= TIE_UT:
            return best
        votes = []
        for session in self._sessions:
            hits = [hit for trace in session
                    if (hit := trace.vote((best.x_cm, best.y_cm), walked[valid], points, vectors)) is not None]
            if not hits:
                continue
            minimum = min(loss for loss, _ in hits)
            tied = np.vstack([ends for loss, ends in hits if loss <= minimum + TIE_UT])
            if np.max(np.ptp(tied, axis=0)) <= 1e-6:
                votes.append((minimum, tied[0]))
        if len(votes) < 2:
            return best
        loss, endpoints = zip(*votes)
        # A trace which happens to end nearby can have a very different turn
        # or a conflicting field. Limit its leverage without counting it again.
        squared = np.square(np.asarray(loss) / LOSS_SCALE_UT)
        weights = np.exp(-.5 * (squared - squared.min()))
        x, y = np.average(endpoints, axis=0, weights=weights)
        return replace(best, x_cm=float(x), y_cm=float(y))
