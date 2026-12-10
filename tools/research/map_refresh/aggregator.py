"""Offline magnetic-map change proposals. No package writes, network, or persistent IDs.

One call = one immutable map version, frame and time window. Residuals in µT are
observation minus the *same* baseline cell, not differences between visits.
Session IDs must represent independent traversals (not chunks of the same walk).
"""

import math
from collections import defaultdict
from collections.abc import Mapping
from statistics import median


def _number(x):
    return isinstance(x, (int, float)) and not isinstance(x, bool) and math.isfinite(x)


def _triple(v):
    return isinstance(v, (list, tuple)) and len(v) == 3 and all(map(_number, v))


def package_cells(mag_field, *, min_samples=5):
    """Adapt a decoded magField to invariant-feature cells, NEVER to map XYZ.

    Null cells and known interpolations are not references. For magmap.py's
    default build, even a count of 1–4 can be an interpolation. When the package
    lacks counts, measured-vs-filled support is unknown; enforce that upstream
    with a survey mask before using these proposals beyond an offline experiment.
    """
    cols, rows = mag_field["cols"], mag_field["rows"]
    if any(type(n) is not int or n <= 0 for n in (cols, rows, min_samples)):
        raise ValueError("positive grid dimensions and minimum reference samples required")
    means, sigmas, counts = mag_field["cells"], mag_field["sigma"], mag_field.get("counts")
    if any(len(a) != rows * cols for a in (means, sigmas, counts) if a is not None):
        raise ValueError("magField arrays must match rows * cols")
    cells = {}
    for i, (mean, sigma) in enumerate(zip(means, sigmas)):
        if counts is not None and (type(counts[i]) is not int or counts[i] < 0):
            raise ValueError("invalid reference count")
        if mean is None or sigma is None or (counts is not None and counts[i] < min_samples):
            continue
        if not _triple(mean) or not _triple(sigma) or min(sigma) < 0:
            raise ValueError("invalid magField mean or sigma")
        cells[i] = {"mean_ut": tuple(mean), "sigma_ut": tuple(sigma), "frame": "invariant_features"}
    return cells


def _change(votes, sigma, frame, floor, min_shift, min_effect):
    delta = [median(axis) for axis in zip(*votes)]
    mad = [1.4826 * median(abs(x - m) for x in axis) for axis, m in zip(zip(*votes), delta)]
    if frame == "map_xyz":
        shift = math.hypot(*delta)
        weights = [abs(x) / shift if shift else 0.0 for x in delta]
        # Upper bound on projected SD with unknown inter-axis correlations.
        def projected(scales):
            return sum(w * s for w, s in zip(weights, scales))
        effect = shift / max(floor, projected(sigma), projected(mad))
        distances = [math.dist(v, delta) for v in votes]
    else:
        # |B|, Bz and Bh are correlated. One channel must independently clear
        # BOTH gates; do not combine one channel's µT and another channel's z.
        effects = [abs(d) / max(floor, s, m) for d, s, m in zip(delta, sigma, mad)]
        k = max(range(3), key=lambda i: min(abs(delta[i]) / min_shift, effects[i] / min_effect))
        shift, effect = abs(delta[k]), effects[k]
        distances = [max(abs(x - m) for x, m in zip(v, delta)) for v in votes]
    return delta, mad, shift, effect, [d <= max(floor, shift / 2) for d in distances]


def aggregate(cells, records, *, frame="map_xyz", min_sessions=3, min_confidence=.8,
              min_shift_ut=3., min_effect=2., noise_floor_ut=1.):
    """Return diagnostics and shadow candidates; do not mutate either input.

    cells: {int cell_id: {mean_ut: [3], sigma_ut: [3]}}. For current packages
    use package_cells(mag_field) AND frame="invariant_features" ([|B|,Bz,Bh]).
    "map_xyz" requires independently registered [map +x, map +y, up] statistics.
    records: iterable of {cell_id, residual_ut: [3], confidence: 0..1,
    session_id: str, device_bias: bool}. Both vectors use the selected frame;
    an explicit conflicting record frame is rejected. A known bias quarantines
    the whole session. IDs are only used for deduplication, never returned.
    """
    if frame not in ("map_xyz", "invariant_features"):
        raise ValueError("unknown magnetic representation")
    if type(min_sessions) is not int or min_sessions < 2:
        raise ValueError("at least two independent sessions required")
    if not _number(min_confidence) or not 0 <= min_confidence <= 1:
        raise ValueError("invalid tracking confidence gate")
    if not all(_number(x) and x > 0 for x in (min_shift_ut, min_effect, noise_floor_ut)):
        raise ValueError("shift, standardized effect and noise floor must be positive")
    for i, cell in cells.items():
        if (type(i) is not int or i < 0 or cell.get("frame", frame) != frame
                or not _triple(cell.get("mean_ut")) or not _triple(cell.get("sigma_ut"))
                or min(cell["sigma_ut"]) < 0):
            raise ValueError("invalid reference cell or mismatched frame")

    records = list(records)  # a later bias flag vetoes earlier rows of the same walk
    biased = {r["session_id"] for r in records if isinstance(r, Mapping)
              and isinstance(r.get("session_id"), str) and r.get("device_bias") is True}
    counts = dict(input_records=len(records), accepted_records=0, invalid_records=0,
                  biased_records=0, low_confidence_records=0, unmapped_records=0,
                  baseline_cells=len(cells), observed_cells=0, eligible_cells=0, candidate_cells=0)
    groups = defaultdict(lambda: defaultdict(list))
    for r in records:
        if not isinstance(r, Mapping):
            counts["invalid_records"] += 1
            continue
        i, sid, conf, v = (r.get(k) for k in ("cell_id", "session_id", "confidence", "residual_ut"))
        if (type(i) is not int or i < 0 or not isinstance(sid, str) or not sid.strip()
                or type(r.get("device_bias")) is not bool or r.get("frame", frame) != frame
                or not _number(conf) or not 0 <= conf <= 1 or not _triple(v)):
            counts["invalid_records"] += 1
        elif sid in biased:
            counts["biased_records"] += 1
        elif conf < min_confidence:
            counts["low_confidence_records"] += 1
        elif i not in cells:
            counts["unmapped_records"] += 1
        else:
            counts["accepted_records"] += 1
            groups[i][sid].append((*v, conf))

    candidates, stats = [], []
    for i, sessions in sorted(groups.items()):
        # Three residual components plus tracking confidence; one vote per walk.
        summaries = [tuple(median(c) for c in zip(*rows)) for rows in sessions.values()]
        delta, mad, shift, effect, agree = _change(
            [v[:3] for v in summaries], cells[i]["sigma_ut"], frame, noise_floor_ut,
            min_shift_ut, min_effect)
        n, a = len(summaries), sum(agree)
        counts["eligible_cells"] += int(n >= min_sessions)
        status = ("insufficient_sessions" if n < min_sessions else
                  "below_effect" if shift < min_shift_ut or effect < min_effect else
                  "no_consensus" if a < min_sessions or 3 * a < 2 * n else "candidate")
        # For ranking only, not a probability or a simulated calibration result.
        q = median(v[3] for v, ok in zip(summaries, agree) if ok) if a else 0.
        score = q * (a / n) * (a / (a + 1)) * (effect / (effect + 1))
        row = dict(cell_id=i, status=status, n_sessions=n, n_inliers=a, delta_ut=delta,
                   mad_ut=mad, shift_ut=shift, effect_size=effect, confidence=score)
        stats.append(row)
        if status == "candidate":
            new = [m + d for m, d in zip(cells[i]["mean_ut"], delta)]
            candidates.append(dict(row, proposed_mean_ut=new))
    counts.update(observed_cells=len(stats), candidate_cells=len(candidates))
    return {"frame": frame, "candidates": candidates, "stats": stats, "counts": counts}
