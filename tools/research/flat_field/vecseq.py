"""Survey-shape magnetic sequence diagnostic (metres and microtesla).

The held-out survey supplies relative ARKit path shape and, for V, ARKit attitude.
Only the final correctness/coverage accounting sees the absolute held-out position.
These results are an oracle-input comparison, not a camera-off PDR cold-start replay.
"""
import argparse
import json
import math
import os
from dataclasses import asdict, dataclass
from pathlib import Path

import numpy as np

CS = 0.5
DEFAULT_ROTATIONS = np.radians(np.arange(0, 360, 10))
MIN_COVERAGE = 0.8
CORRECT_M = 2.0
RIVAL_M = 3.0


def sess(site):
    # appbias installs the survey bias calibration and the route-verification loader path.
    import appbias  # noqa: F401
    import load

    sessions = []
    root = Path(os.environ.get("HPASS_PRIVATE", "work/private")) / site / "build"
    for path in sorted(root.glob("*")):
        session = load.load_session(path)
        if session is None:
            continue
        a = session["a"]
        horizontal = np.hypot(a[:, 5], a[:, 6])
        sessions.append(dict(name=session["name"], xy=a[:, 1:3],
                             S=np.column_stack((a[:, 3], a[:, 4], horizontal)),
                             V=a[:, [5, 6, 4]]))
    return sessions


def indices(xy, shape):
    """Return safe array indices and validity; a negative coordinate is outside."""
    x, y = xy[..., 0], xy[..., 1]
    valid = (x >= 0) & (x < shape[1] * CS) & (y >= 0) & (y < shape[0] * CS)
    i = (np.where(valid, x, 0) / CS).astype(np.intp)
    j = (np.where(valid, y, 0) / CS).astype(np.intp)
    return j, i, valid


def grid(sessions, key, shape):
    sums = np.zeros(shape + (3,))
    counts = np.zeros(shape, dtype=np.int64)
    for session in sessions:
        features = session[key]
        j, i, valid = indices(session["xy"], shape)
        valid &= np.isfinite(features).all(axis=1)
        np.add.at(sums, (j[valid], i[valid]), features[valid])
        np.add.at(counts, (j[valid], i[valid]), 1)
    field = np.full_like(sums, np.nan)
    covered = counts >= 3
    field[covered] = sums[covered] / counts[covered, None]
    return field


def resample(xy, features, step=CS):
    if not len(xy):
        return xy, features
    keep = [0]
    for k in range(1, len(xy)):
        if np.linalg.norm(xy[k] - xy[keep[-1]]) >= step:
            keep.append(k)
    return xy[keep], features[keep]


def score_endpoints(field, endpoints, relative_xy, observed, key, rotations,
                    batch_size=256):
    """Minimum demeaned RMS over headings for each endpoint, working in small batches."""
    scores = np.full(len(endpoints), np.inf)
    for angle in rotations:
        c, s = math.cos(angle), math.sin(angle)
        rotation = np.array([[c, -s], [s, c]])
        offsets = relative_xy @ rotation.T
        features = observed.copy()
        if key == "V":
            features[:, :2] = observed[:, :2] @ rotation.T
        for start in range(0, len(endpoints), batch_size):
            batch = endpoints[start:start + batch_size]
            j, i, inside = indices(batch[:, None, :] + offsets, field.shape[:2])
            residual = field[j, i] - features
            valid = inside & np.isfinite(residual).all(axis=2)
            count = valid.sum(axis=1)
            residual = np.where(valid[..., None], residual, 0)
            divisor = np.maximum(count, 1)
            mean = residual.sum(axis=1) / divisor[:, None]
            centered = np.where(valid[..., None], residual - mean[:, None, :], 0)
            rms = np.sqrt(np.square(centered).sum(axis=(1, 2)) / (3 * divisor))
            rms[count < MIN_COVERAGE * len(observed)] = np.inf
            current = scores[start:start + len(batch)]
            np.minimum(current, rms, out=current)
    return scores


def decide(endpoints, scores):
    """Blind spatial decision. Other headings at the same location are not rivals."""
    if not np.isfinite(scores).any():
        return None, "no_candidate"
    winner_index = int(np.argmin(scores))
    winner = endpoints[winner_index]
    far = np.linalg.norm(endpoints - winner, axis=1) >= RIVAL_M
    rivals = scores[far & np.isfinite(scores)]
    if not len(rivals):
        return winner, "no_rival"
    best, runner_up = scores[winner_index], rivals.min()
    # Even a perfect fit must abstain when a distant endpoint fits equally well.
    tied = math.isclose(best, runner_up, rel_tol=1e-12, abs_tol=1e-10)
    return winner, "unique" if not tied and runner_up >= 1.25 * best else "ambiguous"


@dataclass
class Counts:
    windows: int = 0
    truth_covered: int = 0
    best_correct: int = 0
    correct_unique: int = 0
    wrong_unique: int = 0
    abstained: int = 0
    no_candidate: int = 0
    no_rival: int = 0

    def record(self, prediction, decision, truth, covered):
        self.windows += 1
        self.truth_covered += int(covered)
        correct = prediction is not None and np.linalg.norm(prediction - truth) <= CORRECT_M
        self.best_correct += int(correct)
        if decision == "unique":
            self.correct_unique += int(correct)
            self.wrong_unique += int(not correct)
        else:
            self.abstained += 1
            self.no_candidate += int(decision == "no_candidate")
            self.no_rival += int(decision == "no_rival")


def evaluate_sessions(sessions, length_m, key, rotations=DEFAULT_ROTATIONS):
    if not math.isfinite(length_m) or length_m <= 0 or key not in ("S", "V"):
        raise ValueError("length must be positive and feature must be S or V")
    counts = Counts()
    for held, test in enumerate(sessions):
        train = sessions[:held] + sessions[held + 1:]
        # Build extent and support from this training fold alone.
        extent = np.zeros(2)
        for session in train:
            xy = session["xy"]
            usable = xy[np.isfinite(xy).all(axis=1) & (xy >= 0).all(axis=1)]
            if len(usable):
                extent = np.maximum(extent, usable.max(axis=0))
        cols, rows = (extent / CS).astype(int) + 1
        field = grid(train, key, (rows, cols))
        endpoints = (np.argwhere(np.isfinite(field[..., 0]))[:, ::-1] + 0.5) * CS
        xy, features = resample(test["xy"], test[key])
        if not len(xy):
            continue
        walked = np.r_[0., np.cumsum(np.linalg.norm(np.diff(xy, axis=0), axis=1))]
        for start in range(0, len(xy), 6):
            stop = int(np.searchsorted(walked, walked[start] + length_m))
            if stop >= len(xy):
                break
            path = xy[start:stop + 1]
            scores = score_endpoints(field, endpoints, path - path[-1],
                                     features[start:stop + 1], key, rotations)
            prediction, decision = decide(endpoints, scores)
            # Ground truth is used only to label the completed decision and its support.
            j, i, inside = indices(path, field.shape[:2])
            covered = (inside & np.isfinite(field[j, i, 0])).mean() >= MIN_COVERAGE
            counts.record(prediction, decision, path[-1], covered)
    return counts


def evaluate(site, L, key, rots=DEFAULT_ROTATIONS):
    """Legacy three-value API; both rates now use all eligible survey windows."""
    counts = evaluate_sessions(sess(site), L, key, rots)
    n = counts.windows
    return n, counts.best_correct / n if n else np.nan, counts.correct_unique / n if n else np.nan


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sites", help="comma-separated private survey site IDs")
    parser.add_argument("--lengths", type=float, nargs="+", default=[5, 10, 15, 20],
                        help="minimum walked metres in the resampled survey trajectory")
    parser.add_argument("--json", action="store_true", help="print raw counts as JSON")
    args = parser.parse_args()
    results = []
    for site in args.sites.split(","):
        sessions = sess(site)
        for length in args.lengths:
            for key in ("S", "V"):
                counts = evaluate_sessions(sessions, length, key)
                row = dict(site=site, length_m=length, feature=key,
                           input_mode="survey_shape_and_attitude_oracle", **asdict(counts))
                results.append(row)
                if not args.json:
                    print(f"{site} {length:g} m {key} 调查轨迹对照：总窗口 {counts.windows}，"
                          f"真值覆盖 {counts.truth_covered}，最佳正确 {counts.best_correct}，"
                          f"唯一正确 {counts.correct_unique}，唯一错报 {counts.wrong_unique}，"
                          f"弃报 {counts.abstained}（无候选 {counts.no_candidate}，"
                          f"无远处对手 {counts.no_rival}）", flush=True)
    if args.json:
        print(json.dumps(results))


if __name__ == "__main__":
    main()

