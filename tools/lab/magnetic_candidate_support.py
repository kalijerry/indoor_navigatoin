"""Offline comparison of magnetic candidate support at paired public replay clocks.

Only disjoint build routes supply position labels. Expanded labels interpolate
surveyed build waypoints; native test waypoints never enter retrieval. No
ranking changes an estimator fix. Exports only aggregate counts.
"""

from bisect import bisect_right
from collections import Counter, defaultdict
from dataclasses import dataclass
import argparse
import json
import math
from pathlib import Path
import re
from statistics import median

import radio_cold_start_audit as radio


MODES = (
    ("sparse_magnitude", False, (0,), False),
    ("dense_magnitude", True, (0,), False),
    ("dense_vertical_horizontal", True, (1, 2), False),
    ("sparse_vector_sequence", False, (1, 2), True),
    ("dense_vector_sequence", True, (1, 2), True),
)


def gravity_features(magnetic, rotation):
    """Return magnitude, signed vertical and unsigned horizontal field (µT)."""
    x, y, z = rotation
    n = x*x + y*y + z*z
    if not 0 <= n <= 1.000001 or not all(map(math.isfinite, magnetic)):
        return None
    if n > 1:
        x, y, z = (value/math.sqrt(n) for value in rotation)
        n = 1
    w = math.sqrt(1-n)
    up = (2*(x*z-w*y), 2*(y*z+w*x), 1-2*(x*x+y*y))
    total = math.hypot(*magnetic)
    vertical = sum(a*b for a, b in zip(magnetic, up))
    if not math.isfinite(total) or not math.isfinite(vertical):
        return None
    return total, vertical, math.sqrt(max(0, total*total-vertical*vertical))


def causal_features(magnetic, rotation):
    """Join each reading only to a previous or same-time attitude, at most 150 ms old."""
    ordered = iter(sorted(rotation))
    pending = next(ordered, None)
    previous = None
    for t, value in sorted(magnetic):
        while pending is not None and pending[0] <= t:
            previous, pending = pending, next(ordered, None)
        if previous is not None and t-previous[0] <= 150:
            if feature := gravity_features(value, previous[1]):
                yield t, feature


@dataclass(frozen=True)
class Trace:
    times: tuple
    features: tuple
    waypoints: tuple

    def descriptor(self, t):
        left, right = bisect_right(self.times, t-8000), bisect_right(self.times, t)
        history = self.times[left:right]
        if not history or any(b-a > 500 for a, b in zip((t-8000,)+history, history+(t,))):
            return None
        bands = []
        for end in range(t-6000, t+1, 2000):
            stop = bisect_right(self.times, end, left, right)
            if stop == left:
                return None
            bands.append(tuple(map(median, zip(*self.features[left:stop]))))
            left = stop
        return tuple(bands)


def load_trace(path, height_cm, flip_y):
    readings = defaultdict(list)
    waypoints = []
    with path.open(encoding="utf-8") as src:
        for line in src:
            items = line.rstrip().split("\t")
            if len(items) < 4 or items[0].startswith("#"):
                continue
            key = items[1]
            if key == "TYPE_WAYPOINT":
                x, y = (100*float(v) for v in items[2:4])
                if not math.isfinite(x) or not math.isfinite(y):
                    raise ValueError("non-finite surveyed point")
                waypoints.append((int(items[0]), (x, height_cm-y if flip_y else y)))
            elif len(items) >= 5 and key in ("TYPE_MAGNETIC_FIELD", "TYPE_ROTATION_VECTOR"):
                readings[key].append((int(items[0]), tuple(map(float, items[2:5]))))
    waypoints.sort()
    if any(a[0] == b[0] for a, b in zip(waypoints, waypoints[1:])):
        raise ValueError("ambiguous surveyed timestamp")
    rows = list(causal_features(readings["TYPE_MAGNETIC_FIELD"], readings["TYPE_ROTATION_VECTOR"]))
    return Trace(tuple(t for t, _ in rows), tuple(v for _, v in rows), tuple(waypoints))


def interpolated_build_points(waypoints):
    """Sample only interior clocks bracketed by a build pair at most 15 s apart."""
    for (t0, a), (t1, b) in zip(waypoints, waypoints[1:]):
        if 0 < t1-t0 <= 15000:
            for t in range(t0+1000, t1, 1000):
                f = (t-t0)/(t1-t0)
                yield t, tuple(x+(y-x)*f for x, y in zip(a, b))


def distance(a, b, channels, sequence):
    endpoints = tuple(a[-1][i]-b[-1][i] for i in channels)
    level = sum(v*v for v in endpoints)
    if not sequence:
        return level
    shape = sum((x[i]-y[i]-end)**2 for x, y in zip(a[:-1], b[:-1]) for i, end in zip(channels, endpoints))
    return level + shape/3


def shortlist(query, bank, channels, sequence):
    out = []
    # Keep stable donor ordering for exact ties.
    for _, pos in sorted(((distance(query, f, channels, sequence), pos) for f, pos in bank),
                         key=lambda pair: pair[0]):
        if all(math.dist(pos, seen) >= 300 for seen in out):
            out.append(pos)
            if len(out) == 5:
                break
    return out


def score(entries, fetch, banks):
    counts = {name: Counter(ranked=0, bank_near=0, top5_near=0, top1_near=0, top1_wrong=0)
              for name, *_ in MODES}
    cache = {}
    first_routes, gain, loss = set(), set(), set()
    for route, stamp, truth in entries:
        if stamp is None or truth is None:
            continue
        key = route, stamp
        if key not in cache:
            query = fetch(route).descriptor(stamp)
            cache[key] = {name: shortlist(query, banks[dense], channels, seq)
                          for name, dense, channels, seq in MODES} if query is not None else {}
        positions = cache[key]
        if not positions:
            continue
        bank_near = {dense: any(math.dist(p, truth) <= 200 for _, p in bank)
                     for dense, bank in banks.items()}
        hit = {}
        for name, dense, *_ in MODES:
            picked = positions[name]
            errors = [math.dist(pos, truth) for pos in picked]
            hit[name] = min(errors) <= 200
            counts[name].update({"ranked": 1, "bank_near": int(bank_near[dense]), "top5_near": int(hit[name]),
                                 "top1_near": int(errors[0] <= 200), "top1_wrong": int(errors[0] > 500)})
        if hit["dense_vector_sequence"]:
            first_routes.add(route)
        if hit["dense_vector_sequence"] and not hit["sparse_magnitude"]:
            gain.add(route)
        if hit["sparse_magnitude"] and not hit["dense_vector_sequence"]:
            loss.add(route)
    return {"queries_including_unavailable": len(entries), "distinct_ranked_route_clocks": sum(bool(x) for x in cache.values()),
            "arms": counts, "dense_vector_hit_routes": len(first_routes),
            "dense_vector_vs_sparse_magnitude_routes_with_gain": len(gain),
            "dense_vector_vs_sparse_magnitude_routes_with_loss": len(loss)}


def evaluate(floor, manifest, track_path, seeds=5):
    cfg = json.loads(manifest.read_text(encoding="utf-8"))
    train, test = cfg["build"], cfg["test"]
    if (not isinstance(train, list) or not isinstance(test, list) or not train or not test
            or not all(isinstance(k, str) and re.fullmatch(r"[a-zA-Z0-9_-]+", k) for k in train+test)
            or len(set(train+test)) != len(train+test) or not isinstance(cfg.get("flip_y"), bool)
            or cfg.get("drift") != "imu" or type(seeds) is not int or seeds < 1):
        raise ValueError("expected a disjoint public IMU split and positive seed count")
    runs = radio.load_track(track_path)
    if set(runs) != {(s, i) for s in test for i in range(1, seeds+1)}:
        raise ValueError("missing or unexpected route/seed in supplied track")
    height = json.loads((floor/"floor_info.json").read_text(encoding="utf-8"))["map_info"]["height"]*100

    def load(route):
        return load_trace(floor/"path_data_files"/(route+".txt"), height, cfg["flip_y"])

    sparse, intermediate = [], []
    for route in train:
        trace = load(route)
        for points, bank in ((trace.waypoints, sparse), (interpolated_build_points(trace.waypoints), intermediate)):
            for t, xy in points:
                if feature := trace.descriptor(t):
                    bank.append((feature, xy))
    if not sparse or not intermediate:
        raise ValueError("both surveyed and interpolated build descriptors are required")
    banks = {False: sparse, True: sparse + intermediate}
    traces = {route: load(route) for route in test}
    first = []
    waypoints = []
    for route in test:
        for seed in range(1, seeds+1):
            # Missing aligned truth at the first publication is not replaced by a later fix.
            tick = next((row for row in runs[route, seed] if row.shown is not None), None)
            first.append((route, tick.stamp, tick.truth) if tick else (route, None, None))
        waypoints.extend((route, t//250*250, xy) for t, xy in traces[route].waypoints)
    return {"scope": "offline_public_candidate_order_only", "build_routes": len(train), "test_routes": len(test),
            "sparse_build_descriptors": len(sparse), "interpolated_build_descriptors": len(intermediate),
            "seeds_per_route": seeds, "first_exported_report": score(first, traces.__getitem__, banks),
            "original_test_waypoints": score(waypoints, traces.__getitem__, banks)}


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--floor", type=Path, required=True, help="original public floor directory")
    p.add_argument("--manifest", type=Path, required=True, help="prepared public IMU split")
    p.add_argument("--track", type=Path, required=True, help="unaltered public evaluator export")
    p.add_argument("--seeds", type=int, default=5)
    args = p.parse_args(argv)
    try:
        result = evaluate(args.floor, args.manifest, args.track, args.seeds)
    except (OSError, ValueError, TypeError, KeyError, radio.AuditError):
        p.exit(2, "Cannot verify the public replay inputs.\n")
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
