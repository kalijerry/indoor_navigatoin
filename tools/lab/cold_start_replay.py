#!/usr/bin/env python3
"""Paired camera-free acceptance replay on prepared Lab sessions."""

from __future__ import annotations

import argparse
from bisect import bisect_left, bisect_right
from collections import Counter, defaultdict
import csv
from dataclasses import dataclass, replace
import hashlib
import hmac
import json
import math
import os
from pathlib import Path
import random
import re
import statistics
import subprocess
import tempfile
import threading
from concurrent.futures import ThreadPoolExecutor

from office_metrics import Unit, poly_distance


POINT = tuple[float, float]
HORIZONS = (5, 10, 15, 20)
FOLLOWUP_CM = 3000
START_SPACING_CM = 200
MAX_REF_GAP_MS = 500
MAX_STATE_AGE_MS = 500
LOSS_LEAD_MS = 12000
CONTROLLED_LEAD_MS = 3500
WINDOW_EPOCH_MS = 60000
ARMS = ("existing", "candidate")
LOSS_MODES = {"reacquisition": LOSS_LEAD_MS, "recovery_controlled": CONTROLLED_LEAD_MS}
MODES = ("cold", *LOSS_MODES, "tracking")
TRACK_STRATA = ("all", "turn", "adjacent_corridor", "parallel_barrier_proxy")
# At most this many hpass-eval processes at once (main sets it from --jobs). hpass-eval is single-threaded, so
# CI runs one per core. Each call writes its own files and results are gathered in a fixed order, so the
# report is identical for any job count.
JOBS = 1
EVAL_SLOTS = threading.BoundedSemaphore(JOBS)
BASIC_FLAGS = ("--motion", "pdr-imu", "--carry-motion", "--stationary-freeze", "--no-ble", "--no-cold-compass")


def geometry_flags(cohort, legacy_ilc_rooms=False):
    # ILC floor rectangles rasterize occupancy. They carry no room or door semantics.
    return ("--rooms",) if cohort.label != "public/ilc-imu" or legacy_ilc_rooms else ()


def interpolate(left, right, fraction):
    return tuple(a + (b - a) * fraction for a, b in zip(left, right))


class Reference:
    """One contiguous reference segment in map centimeters and recording milliseconds."""

    def __init__(self, rows):
        self.times = [row[0] for row in rows]
        self.points = [row[1:] for row in rows]
        self.distances = [0.0]
        for a, b in zip(self.points, self.points[1:]):
            self.distances.append(self.distances[-1] + math.dist(a, b))

    def at(self, timestamp):
        j = bisect_left(self.times, timestamp)
        if j < len(self.times) and self.times[j] == timestamp:
            return self.points[j], self.distances[j]
        if not 0 < j < len(self.times):
            return None
        fraction = (timestamp - self.times[j - 1]) / (self.times[j] - self.times[j - 1])
        distance = self.distances[j - 1] + fraction * (self.distances[j] - self.distances[j - 1])
        return interpolate(self.points[j - 1], self.points[j], fraction), distance

    def at_distance(self, distance):
        j = bisect_left(self.distances, distance)
        if j == len(self.distances):
            return None
        if self.distances[j] == distance:
            return self.times[j], self.points[j]
        fraction = (distance - self.distances[j - 1]) / (self.distances[j] - self.distances[j - 1])
        timestamp = self.times[j - 1] + fraction * (self.times[j] - self.times[j - 1])
        return timestamp, interpolate(self.points[j - 1], self.points[j], fraction)


def reference_groups(path, group_column=None):
    groups = defaultdict(list)
    with path.open(encoding="utf-8-sig", newline="") as stream:
        for row in csv.DictReader(stream):
            point = tuple(float(row[key]) for key in ("t_ms", "x_cm", "y_cm"))
            rows = groups[row[group_column] if group_column else None]
            if rows and point == rows[-1]:
                continue
            if not all(map(math.isfinite, point)) or (rows and point[0] <= rows[-1][0]):
                raise ValueError("reference must be finite and strictly chronological")
            rows.append(point)
    return {key: tuple(reference_segments(rows)) for key, rows in groups.items()}


def reference_segments(rows):
    segment = []
    for row in rows:
        if segment and row[0] - segment[-1][0] > MAX_REF_GAP_MS:
            if len(segment) >= 2:
                yield Reference(segment)
            segment = []
        segment.append(row)
    if len(segment) >= 2:
        yield Reference(segment)


@dataclass(frozen=True)
class Session:
    label: str
    source: str
    directory: Path
    ref: tuple[Reference, ...]
    imu_first: int
    imu_last: int


@dataclass(frozen=True)
class Trial:
    name: str
    session: Session
    reference: Reference
    mode: str
    start_ms: int
    end_ms: int

    @property
    def offset(self):
        return WINDOW_EPOCH_MS - self.start_ms


@dataclass(frozen=True)
class Update:
    t_ms: int
    position: POINT | None
    reset: bool = False
    candidates: tuple[POINT, ...] = ()
    sequence_handoff: bool | None = None
    filter_estimate: POINT | None = None
    sequence_endpoint_count: int | None = None
    sequence_retrieval_status: str | None = None
    sequence_retrieval_method: str | None = None
    sequence_search: tuple[int, int, float] | None = None


def distribution(values):
    values = sorted(values)
    if not values:
        return {"n": 0, "median": None, "p90": None}
    return {"n": len(values), "median": statistics.median(values),
            "p90": values[round((len(values) - 1) * 0.9)]}


def load_track(path):
    groups = defaultdict(list)
    with path.open(encoding="utf-8", newline="") as stream:
        reader = csv.DictReader(stream)
        required = {"session", "run", "t_ms", "est_x", "est_y", "published", "forced_reset"}
        if not required.issubset(reader.fieldnames or ()):
            raise ValueError("invalid evaluator track schema")
        for row in reader:
            state = row["published"]
            reset = row["forced_reset"]
            if state not in ("0", "1") or reset not in ("0", "1"):
                raise ValueError("invalid publication state")
            handoff = row.get("sequence_handoff")
            if handoff not in (None, "0", "1"):
                raise ValueError("invalid handoff state")
            endpoint_count = row.get("sequence_endpoint_count")
            status = row.get("sequence_retrieval_status")
            method = row.get("sequence_retrieval_method")
            endpoint_count = int(endpoint_count) if endpoint_count else None
            if endpoint_count is not None and endpoint_count < 0:
                raise ValueError("invalid sequence endpoint count")
            search = None
            if row.get("sequence_search_index") and int(row["sequence_search_index"]) > 0:
                index = int(row["sequence_search_index"])
                poses = int(row["sequence_search_poses"])
                elapsed_ms = float(row["sequence_search_elapsed_ms"])
                if poses < 0 or not math.isfinite(elapsed_ms) or elapsed_ms < 0:
                    raise ValueError("invalid sequence search cost")
                search = index, poses, elapsed_ms
            estimate = None
            if state == "1" or (handoff == "1" and row["est_x"] and row["est_y"]):
                estimate = (float(row["est_x"]), float(row["est_y"]))
                if not all(map(math.isfinite, estimate)):
                    raise ValueError("invalid filter estimate")
            candidates = tuple(tuple(map(float, pair.split(":"))) for pair in
                               (row.get("sequence_candidates") or "").split("|") if pair)
            groups[row["session"], int(row["run"])].append(Update(
                int(row["t_ms"]), estimate if state == "1" else None, reset == "1", candidates,
                None if handoff is None else handoff == "1", estimate, endpoint_count, status or None, method or None, search))
    if any(any(a.t_ms > b.t_ms for a, b in zip(rows, rows[1:])) for rows in groups.values()):
        raise ValueError("unordered evaluator track")
    return groups


def active_at(updates, times, timestamp, min_time):
    index = bisect_right(times, timestamp) - 1
    if index >= 0 and times[index] >= max(min_time, timestamp - MAX_STATE_AGE_MS):
        return updates[index].position
    return None


def score_trial(trial, updates, has_support):
    ref = trial.reference
    times = [row.t_ms for row in updates]
    start = trial.start_ms
    result = {"window": trial.name, "session": trial.session.label, "source": trial.session.source,
              "mode": trial.mode, "start_offset_m": round(ref.at(start)[1] / 100, 3)}
    if trial.mode in LOSS_MODES:
        marks = [row.t_ms for row in updates if row.reset]
        if len(marks) != 1 or not start <= marks[0] <= trial.end_ms:
            raise ValueError("expected one forced loss inside every reacquisition window")
        start = marks[0]
        result["reset_delay_ms"] = start - trial.start_ms
        position = active_at(updates, times, start - 1, trial.start_ms - LOSS_MODES[trial.mode])
        before_loss = ref.at(start - 1)
        error = math.dist(position, before_loss[0]) / 100 if position is not None and before_loss is not None else None
        result["active_before_loss"] = position is not None
        result["pre_loss_error_m"] = error
        result["pre_loss_correct"] = error is not None and error <= 3 if before_loss is not None else None
    start_point, start_distance = ref.at(start)
    result["start_map_supported"] = has_support(start_point)
    result["first_fix_m"] = None
    result["first_fix_error_m"] = None
    published = []
    searches = {}
    after_end = min(trial.end_ms, ref.times[-1])
    for update in updates:
        if start <= update.t_ms <= after_end and update.sequence_search is not None:
            index, poses, elapsed_ms = update.sequence_search
            if poses > 0:
                searches.setdefault(index, (poses, elapsed_ms))
    for update in updates:
        if update.position is None or not start <= update.t_ms <= after_end:
            continue
        point, distance = ref.at(update.t_ms)
        distance -= start_distance
        if distance > FOLLOWUP_CM:
            break
        published.append((update.t_ms, distance, math.dist(point, update.position)))
    if searches:
        result["sequence_search_costs"] = list(searches.values())
    if published:
        result["first_fix_m"] = published[0][1] / 100
        result["first_fix_error_m"] = published[0][2] / 100
    result["first_fix_censored_m"] = None if published else min(FOLLOWUP_CM, ref.at(after_end)[1] - start_distance) / 100
    result["post_fix_error_m"] = distribution(error / 100 for _, _, error in published)
    first_correct = next((time for time, _, error in published if error <= 300), None)
    result["first_correct_fix_m"] = next((distance / 100 for _, distance, error in published if error <= 300), None)
    continuation = [error / 100 for time, _, error in published if first_correct is not None and time >= first_correct]
    result["post_first_correct_error_m"] = distribution(continuation)
    for horizon in HORIZONS:
        target = ref.at_distance(start_distance + 100 * horizon)
        eligible = target is not None and target[0] <= trial.end_ms
        result[f"eligible{horizon}"] = eligible
        result[f"active{horizon}"] = None
        result[f"error{horizon}_m"] = None
        result[f"within1m_at{horizon}"] = None
        result[f"within2m_at{horizon}"] = None
        result[f"unique{horizon}"] = None
        result[f"wrong{horizon}"] = None
        result[f"nofix{horizon}"] = None
        if eligible:
            t, point = target
            i = bisect_right(times, t) - 1
            current = updates[i] if i >= 0 and times[i] >= max(start, t - MAX_STATE_AGE_MS) else None
            if trial.mode == "cold":
                candidates = current.candidates if current else ()
                result[f"sequence_available{horizon}"] = bool(candidates)
                for k in (1, 3, 5):
                    result[f"sequence_top{k}_at{horizon}"] = any(
                        math.dist(candidate, point) <= 300 for candidate in candidates[:k])
                    result[f"sequence_top{k}_within1m_at{horizon}"] = any(
                        math.dist(candidate, point) <= 100 for candidate in candidates[:k])
            if current and current.sequence_handoff is not None:
                result[f"sequence_handoff_at{horizon}"] = current.sequence_handoff
                result[f"handoff_estimate_within1m_at{horizon}"] = (
                    current.filter_estimate is not None and math.dist(current.filter_estimate, point) <= 100
                ) if current.sequence_handoff else None
            if current and current.sequence_retrieval_status is not None:
                result[f"sequence_retrieval_at{horizon}"] = {
                    "status": current.sequence_retrieval_status, "method": current.sequence_retrieval_method,
                    "endpoints": current.sequence_endpoint_count,
                }
            position = active_at(updates, times, t, start)
            error = math.dist(point, position) / 100 if position is not None else None
            result[f"active{horizon}"] = position is not None
            result[f"error{horizon}_m"] = error
            result[f"within1m_at{horizon}"] = error is not None and error <= 1
            result[f"within2m_at{horizon}"] = error is not None and error <= 2
            result[f"unique{horizon}"] = error is not None and error <= 3
            result[f"wrong{horizon}"] = (error is not None and error > 5) or any(
                frame_t <= t and e > 500 for frame_t, _, e in published)
            result[f"nofix{horizon}"] = not any(frame_t <= t for frame_t, _, _ in published)
    return result


def coverage_sampler(path):
    field = read_json(path)
    cell, cols, rows = (field[key] for key in ("cellCm", "cols", "rows"))
    cells, sigma = field["cells"], field["sigma"]

    def covered(point):
        x, y = point
        if not (0 <= x <= cols * cell and 0 <= y <= rows * cell):
            return False
        fx, fy = x / cell - 0.5, y / cell - 0.5
        i0, j0 = math.floor(fx), math.floor(fy)
        weight = 0.0
        for i, wx in ((i0, 1 - (fx - i0)), (i0 + 1, fx - i0)):
            for j, wy in ((j0, 1 - (fy - j0)), (j0 + 1, fy - j0)):
                k = min(rows - 1, max(0, j)) * cols + min(cols - 1, max(0, i))
                if cells[k] is not None and sigma[k] is not None:
                    weight += wx * wy
        return weight >= 0.25

    return covered


def map_root(path):
    obj = read_json(path)
    if isinstance(obj, str):
        obj = json.loads(obj)
    if isinstance(obj, dict) and "data" in obj:
        obj = obj["data"]
        if isinstance(obj, str):
            obj = json.loads(obj)
    if not isinstance(obj, dict):
        raise ValueError("unsupported map JSON")
    return obj


def polygon(identifier, vertices):
    if len(vertices) < 6 or len(vertices) % 2:
        return None
    try:
        coords = list(map(float, vertices))
    except (TypeError, ValueError):
        return None
    if not all(map(math.isfinite, coords)):
        return None
    return Unit(identifier, list(zip(coords[::2], coords[1::2])))


def labeled_corridors(obj):
    categories = {"corridor", "hallway", "walkway"}
    return [region for i, entry in enumerate(obj.get("units", []))
            if str(entry.get("category", "")).lower() in categories
            if (region := polygon(entry.get("id", i), entry.get("polygon", []))) is not None]


def passage_bands(obj):
    result = []
    for index, item in enumerate(obj.get("mapElementList", [])):
        if item.get("shapeType") != "MapCross":
            continue
        try:
            ax, ay, bx, by = map(float, item["points"][:4])
            width = float(item["lineWidth"])
        except (ValueError, TypeError, KeyError):
            continue
        length = math.hypot(bx - ax, by - ay)
        if not all(map(math.isfinite, (ax, ay, bx, by, width))) or length == 0 or width <= 0:
            continue
        nx, ny = (ay - by) * width / (2 * length), (bx - ax) * width / (2 * length)
        result.append(Unit(f"passage-{index}", [(ax + nx, ay + ny), (bx + nx, by + ny),
                                                (bx - nx, by - ny), (ax - nx, ay - ny)]))
    return result


def geojson_corridors(path):
    def shapes(obj):
        kind = obj.get("type")
        if kind == "FeatureCollection":
            return [item for feature in obj["features"] for item in shapes(feature)]
        if kind == "Feature":
            return shapes(obj["geometry"])
        if kind == "Polygon":
            return [obj["coordinates"]]
        if kind == "MultiPolygon":
            return obj["coordinates"]
        raise ValueError("corridor mask must use GeoJSON polygons")

    groups = []
    for i, rings in enumerate(shapes(read_json(path))):
        parsed = []
        for ring in rings:
            raw = [tuple(map(float, point[:2])) for point in ring]
            if len(raw) < 4 or raw[0] != raw[-1] or any(not math.isfinite(v) for pt in raw for v in pt):
                raise ValueError("corridor mask rings must be closed finite map-centimeter polygons")
            parsed.append(Unit(f"mask-{i}", raw[:-1]))
        if parsed:
            groups.append(parsed)
    if not groups:
        raise ValueError("corridor mask has no regions")
    return groups


def cross(a, b):
    return a[0] * b[1] - a[1] * b[0]


def delta(a, b):
    return b[0] - a[0], b[1] - a[1]


def boundary(point, region):
    for c, d in region.edges():
        v, w = delta(c, d), delta(c, point)
        if abs(cross(v, w)) < 1e-7 and all(min(a, b) - 1e-7 <= p <= max(a, b) + 1e-7
                                             for a, b, p in zip(c, d, point)):
            return True
    return False


class CorridorMask:
    def __init__(self, groups):
        self.groups = groups
        self.edges = [edge for group in groups for ring in group for edge in ring.edges()]

    def contains(self, point):
        return any((outer.contains(*point) or boundary(point, outer))
                   and all(not hole.contains(*point) or boundary(point, hole) for hole in holes)
                   for outer, *holes in self.groups)

    def intervals(self, a, b):
        direction = delta(a, b)
        length2 = direction[0] ** 2 + direction[1] ** 2
        if length2 == 0:
            return [(0, 1)] if self.contains(a) else []
        cuts = {0.0, 1.0}
        for c, d in self.edges:
            edge, side = delta(c, d), delta(a, c)
            denominator = cross(direction, edge)
            if abs(denominator) > 1e-7:
                t, u = cross(side, edge) / denominator, cross(side, direction) / denominator
                if 0 < t < 1 and -1e-9 <= u <= 1 + 1e-9:
                    cuts.add(t)
            elif abs(cross(side, direction)) < 1e-7:
                for point in (c, d):
                    t = sum(x * y for x, y in zip(delta(a, point), direction)) / length2
                    if 0 < t < 1:
                        cuts.add(t)
        ordered = sorted(cuts)
        return [(lo, hi) for lo, hi in zip(ordered, ordered[1:]) if hi - lo > 1e-9
                and self.contains(interpolate(a, b, (lo + hi) / 2))]

    def clip(self, ref):
        segment = []
        for j, (a, b) in enumerate(zip(ref.points, ref.points[1:])):
            t0, t1 = ref.times[j:j + 2]
            for lo, hi in self.intervals(a, b):
                start = (t0 + (t1 - t0) * lo, *interpolate(a, b, lo))
                end = (t0 + (t1 - t0) * hi, *interpolate(a, b, hi))
                if segment and not math.isclose(segment[-1][0], start[0], rel_tol=0, abs_tol=1e-5):
                    yield Reference(segment)
                    segment = []
                if not segment:
                    segment.append(start)
                segment.append(end)
        if segment:
            yield Reference(segment)


class TrackingGeometry:
    def __init__(self, map_path, sessions, mask=None):
        obj = map_root(map_path)
        self.corridors = ([group[0] for group in mask.groups if len(group) == 1]
                          if mask is not None else labeled_corridors(obj))
        # Touching or overlapping authored polygons are often one turning passage.
        self.adjacent = {a.id: [b for b in self.corridors if a.id != b.id and 10 <= poly_distance(a, b) <= 600]
                         for a in self.corridors}
        floor = [region for vertices in obj.get("floorPolygons", [])
                 if isinstance(vertices, list) and (region := polygon(None, vertices)) is not None]
        self.floor = self.grid(floor)
        self.lanes = defaultdict(list)
        if self.floor and not self.corridors:
            for session in sessions:
                for ref in session.ref:
                    for distance in range(150, int(ref.distances[-1]) - 150, 100):
                        _, point = ref.at_distance(distance)
                        a = ref.at_distance(distance - 150)[1]
                        b = ref.at_distance(distance + 150)[1]
                        link = unit_direction(a, b)
                        if link:
                            self.lanes[self.bin(point)].append((point, link))

    @staticmethod
    def bin(point):
        return tuple(math.floor(value / 600) for value in point)

    @classmethod
    def grid(cls, regions):
        cells = defaultdict(list)
        for region in regions:
            x, y = zip(*region.poly)
            low, high = cls.bin((min(x), min(y))), cls.bin((max(x), max(y)))
            for i in range(low[0], high[0] + 1):
                for j in range(low[1], high[1] + 1):
                    cells[i, j].append(region)
        return cells

    def walkable(self, point):
        return any(candidate.contains(*point) for candidate in self.floor.get(self.bin(point), ()))

    def across_barrier(self, a, b):
        if not self.walkable(a) or not self.walkable(b):
            return False
        fractions = (i / 10 for i in range(1, 10))
        return any(not self.walkable(interpolate(a, b, f)) for f in fractions)

    def neighbors(self, point, direction):
        for corridor in self.corridors:
            if corridor.contains(*point) and self.adjacent[corridor.id]:
                return "adjacent_corridor", (corridor, self.adjacent[corridor.id])
        if not self.lanes or direction is None:
            return None, []
        ix, iy = self.bin(point)
        near = []
        for i in range(ix - 1, ix + 2):
            for j in range(iy - 1, iy + 2):
                for other, line in self.lanes.get((i, j), ()):
                    distance = math.dist(point, other)
                    parallel = abs(sum(a * b for a, b in zip(direction, line))) >= math.cos(math.radians(25))
                    cross = abs(sum((b - a) * d for a, b, d in zip(point, other, direction)))
                    if parallel and 150 <= distance <= 600 and cross <= 100 and self.across_barrier(point, other):
                        near.append(other)
        return ("parallel_barrier_proxy", near) if near else (None, [])


def unit_direction(a, b):
    length = math.dist(a, b)
    return tuple((hi - lo) / length for lo, hi in zip(a, b)) if length >= 75 else None


def tracking_plan(trial, geometry):
    ref = trial.reference
    start_d = ref.at(trial.start_ms)[1]
    end_d = ref.at(trial.end_ms)[1]
    for distance in range(math.ceil(start_d), math.floor(end_d) + 1, 50):
        timestamp, point = ref.at_distance(distance)
        if timestamp < trial.start_ms:
            continue
        before = ref.at_distance(max(start_d, distance - 150))[1]
        after = ref.at_distance(min(end_d, distance + 150))[1]
        past, future = unit_direction(before, point), unit_direction(point, after)
        turn = past is not None and future is not None and sum(a * b for a, b in zip(past, future)) <= math.cos(math.pi / 4)
        adjoining, neighbors = geometry.neighbors(point, unit_direction(before, after))
        yield timestamp, point, turn, adjoining, neighbors


def tracking_scores(plan, trial, updates):
    times = [row.t_ms for row in updates]
    strata = {name: [] for name in TRACK_STRATA}
    for timestamp, point, turn, adjoining, neighbors in plan:
        position = active_at(updates, times, timestamp, trial.start_ms)
        error = math.dist(point, position) / 100 if position is not None else None
        score = (error, False)
        strata["all"].append(score)
        if turn:
            strata["turn"].append(score)
        if adjoining:
            if adjoining == "adjacent_corridor":
                current, others = neighbors
                crossed = (position is not None and not current.contains(*position)
                           and any(region.contains(*position) for region in others))
            else:
                crossed = position is not None and any(math.dist(position, neighbor) <= 75 for neighbor in neighbors)
            strata[adjoining].append((error, crossed))
    return strata


def tracking_metrics(samples):
    errors = [error for error, _ in samples if error is not None]
    return {"points": len(samples), "coverage": len(errors) / len(samples) if samples else None,
            "error_m": distribution(errors), "cross_corridor_share":
            sum(crossed for _, crossed in samples) / len(samples) if samples else None}


def tracking_gate(before, after, count):
    if count == 0:
        return {"status": "unresolved", "reason": "no_geometry_stratum"}
    if before["error_m"]["n"] == 0:
        return {"status": "unresolved", "reason": "no_baseline_publications"}
    result = []
    if after["coverage"] < before["coverage"] - 0.07:
        result.append("coverage")
    if after["cross_corridor_share"] > before["cross_corridor_share"] + 0.05:
        result.append("cross_corridor_share")
    for metric, relative, absolute in (("median", 0.05, 0.30), ("p90", 0.15, 0.60)):
        old, new = before["error_m"][metric], after["error_m"][metric]
        if new is None or new > old + max(old * relative, absolute):
            result.append(metric)
    return {"status": "regression" if result else "within_tolerance", "regressed_metrics": result}


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def alias(venue, name):
    salt = os.environ.get("HPASS_LAB_SALT", "cold-replay-v1")
    digest = hmac.new(salt.encode(), f"{venue}/{name}".encode(), hashlib.sha256).hexdigest()[:12]
    return f"route-{digest}"


def members(manifest, key):
    values = [item.get("name") if isinstance(item, dict) else item for item in manifest.get(key, [])]
    return sorted({value for value in values if isinstance(value, str) and value not in ("", ".", "..")
                   and not any(c in value for c in "/\\,\r\n")})


def imu_range(dir):
    with (dir / "imu.csv").open(encoding="utf-8-sig", newline="") as stream:
        reader = csv.reader(stream)
        next(reader, None)
        first, last = None, None
        for row in reader:
            if row:
                timestamp = int(row[0])
                if first is None:
                    first = timestamp
                last = timestamp
        if first is None or last <= first:
            raise ValueError("insufficient IMU support")
        return first, last


def make_session(venue, source, directory, ref):
    first, last = imu_range(directory)
    return Session(alias(venue, directory.name), source, directory, tuple(ref), first, last)


def choose_spread(values, limit):
    if limit == 0 or len(values) <= limit:
        return values
    if limit == 1:
        return [values[len(values) // 2]]
    return [values[round(i * (len(values) - 1) / (limit - 1))] for i in range(limit)]


def choose_trials(session, limit, bounds=None, *, start_offset_cm=0):
    if not 0 <= start_offset_cm < START_SPACING_CM:
        raise ValueError("start offset must be inside a single grid interval")
    starts = []
    for ref in session.ref:
        for distance in range(start_offset_cm, math.floor(ref.distances[-1]) + 1, START_SPACING_CM):
            start = math.ceil(ref.at_distance(distance)[0])
            if start < session.imu_first or start >= min(ref.times[-1], session.imu_last):
                continue
            end_target = ref.at_distance(ref.at(start)[1] + FOLLOWUP_CM + 150)
            end = min(math.ceil(end_target[0]) if end_target else math.floor(ref.times[-1]), session.imu_last)
            if end <= start:
                continue
            reach = ref.at(end)[1] - ref.at(start)[1]
            starts.append((ref, start, end, reach))
    for mode in ("cold", *LOSS_MODES):
        lead = LOSS_MODES.get(mode, 0)
        all_starts = []
        for row in starts:
            ref, start = row[:2]
            if start - lead < session.imu_first:
                continue
            if mode == "recovery_controlled":
                prior = ref.at(start - lead)
                if prior is None or (bounds is not None and any(not 0 <= value <= limit for value, limit in zip(prior[0], bounds))):
                    continue
            all_starts.append(row)
        full = [row for row in all_starts if row[3] >= 2000]
        # Prioritize full-horizon starts in capped runs. Uncapped runs preserve short eligible denominators.
        eligible = full if limit and full else all_starts
        for ref, start, end, _ in choose_spread(eligible, limit):
            yield ref, mode, start, end
    candidates = [(ref, max(math.ceil(ref.times[0]), session.imu_first), min(math.floor(ref.times[-1]), session.imu_last))
                  for ref in session.ref if max(ref.times[0], session.imu_first) < min(ref.times[-1], session.imu_last)]
    if candidates:
        ref, start, end = max(candidates, key=lambda row: row[0].at(row[2])[1] - row[0].at(row[1])[1])
        cap = ref.at_distance(ref.at(start)[1] + 8000)
        yield ref, "tracking", start, min(end, math.ceil(cap[0])) if cap else end


def write_trial(trial, directory):
    directory.mkdir(parents=True)
    start = trial.start_ms - LOSS_MODES.get(trial.mode, 0)
    for name in ("imu.csv", "mag_raw.csv"):
        path = trial.session.directory / name
        if not path.is_file():
            continue
        with path.open(encoding="utf-8-sig", newline="") as src, (directory / name).open("w", encoding="utf-8", newline="") as dst:
            reader, writer = csv.reader(src), csv.writer(dst, lineterminator="\n")
            writer.writerow(next(reader))
            for row in reader:
                if row and start <= (t := int(row[0])) <= trial.end_ms:
                    writer.writerow((t + trial.offset, *row[1:]))
    (directory / "arkit_pose.csv").write_text("t_ms,x_m,y_m,z_m,qx,qy,qz,qw,tracking,limited_reason\n", encoding="utf-8")
    meta = trial.session.directory / "meta.json"
    if meta.is_file():
        source = read_json(meta)
        allowed = {k: source[k] for k in ("format_version", "mag_bias_ut", "imu_quat_frame") if k in source}
        (directory / "meta.json").write_text(json.dumps(allowed), encoding="utf-8")
    if trial.mode == "recovery_controlled":
        with (directory / "warm_start.csv").open("w", encoding="utf-8", newline="") as stream:
            writer = csv.writer(stream, lineterminator="\n")
            writer.writerow(("x_cm", "y_cm"))
            writer.writerow(trial.reference.at(start)[0])
    if trial.mode == "tracking":
        # Known-start control only. Swift receives the selected position, with unknown heading.
        times = trial.reference.times
        selected = [trial.start_ms, *[t for t in times if trial.start_ms < t < trial.end_ms], trial.end_ms]
        with (directory / "truth.csv").open("w", encoding="utf-8", newline="") as stream:
            writer = csv.writer(stream, lineterminator="\n")
            writer.writerow(("t_ms", "x_cm", "y_cm"))
            for t in selected:
                writer.writerow((int(round(t + trial.offset)), *trial.reference.at(t)[0]))


def rate(rows, field):
    eligible = [row for row in rows if row.get(field) is not None]
    count = sum(row[field] for row in eligible)
    return {"n": len(eligible), "count": count, "share": count / len(eligible) if eligible else None,
            "sessions": len({row["session"] for row in eligible})}


def first_fix_km(rows):
    events = Counter(row["first_fix_m"] for row in rows if row["first_fix_m"] is not None)
    censored = Counter(row["first_fix_censored_m"] for row in rows if row["first_fix_m"] is None)
    at_risk = len(rows)
    survival = 1.0
    for distance in sorted(events.keys() | censored.keys()):
        survival *= 1 - events[distance] / at_risk
        if survival <= 0.5:
            return distance
        at_risk -= events[distance] + censored[distance]
    return None


def summarize_acquisition(rows):
    data = {"sessions": len({row["session"] for row in rows}), "windows": len({row["window"] for row in rows}),
            "attempts": len(rows), "start_map_supported": rate(rows, "start_map_supported"),
            "first_fix_m": distribution(row["first_fix_m"] for row in rows if row["first_fix_m"] is not None),
            "first_fix_m_survival_median": first_fix_km(rows),
            "first_correct_fix_m": distribution(row["first_correct_fix_m"] for row in rows if row["first_correct_fix_m"] is not None),
            "censored_first_fix": sum(row["first_fix_m"] is None for row in rows)}
    costs = [cost for row in rows for cost in row.get("sequence_search_costs", ())]
    if costs:
        times = sorted(elapsed_ms for _, elapsed_ms in costs)
        data["sequence_search_cost"] = {
            "sessions": len({row["session"] for row in rows if "sequence_search_costs" in row}),
            "queries": len(costs), "max_poses": max(poses for poses, _ in costs),
            "elapsed_ms": {**distribution(times), "p95": times[math.ceil(0.95 * len(times)) - 1]},
        }
    for horizon in HORIZONS:
        if any(f"sequence_available{horizon}" in row for row in rows):
            data[f"sequence_at{horizon}"] = {
                "available": rate(rows, f"sequence_available{horizon}"),
                **{f"top{k}": rate(rows, f"sequence_top{k}_at{horizon}") for k in (1, 3, 5)},
                **{f"top{k}_within1m": rate(rows, f"sequence_top{k}_within1m_at{horizon}") for k in (1, 3, 5)},
            }
        data[f"eligible{horizon}"] = sum(row[f"eligible{horizon}"] for row in rows)
        data[f"inactive_at{horizon}"] = sum(row[f"active{horizon}"] is False for row in rows)
        for name in ("sequence_handoff_at", "handoff_estimate_within1m_at"):
            field = f"{name}{horizon}"
            if any(field in row for row in rows):
                data[field] = rate(rows, field)
        key = f"sequence_retrieval_at{horizon}"
        diagnosed = [row for row in rows if key in row]
        if diagnosed:
            data[key] = {
                "n": len(diagnosed), "sessions": len({row["session"] for row in diagnosed}),
                "status": dict(Counter(row[key]["status"] for row in diagnosed)),
                "method": dict(Counter(row[key]["method"] for row in diagnosed if row[key]["method"] is not None)),
                "endpoints": distribution(row[key]["endpoints"] for row in diagnosed if row[key]["endpoints"] is not None),
            }
        for name in ("unique", "wrong", "nofix", "within1m_at", "within2m_at"):
            field = f"{name}{horizon}"
            data[field] = rate(rows, field)
    return data


def paired_interval(pairs, field):
    clusters = defaultdict(list)
    for old, new in pairs:
        if old[field] is not None and new[field] is not None:
            clusters[old["session"]].append(int(new[field]) - int(old[field]))
    values = [(sum(rows), len(rows)) for rows in clusters.values()]
    if not values:
        return {"sessions": 0, "delta": None, "ci90": None}
    delta_sum, n = (sum(group) for group in zip(*values))
    limit = None
    if len(values) >= 2:
        rng = random.Random(24681357)
        estimates = []
        for _ in range(2000):
            total, count = (sum(group) for group in zip(*rng.choices(values, k=len(values))))
            estimates.append(total / count)
        estimates.sort()
        limit = [estimates[100], estimates[1899]]
    return {"sessions": len(values), "delta": delta_sum / n, "ci90": limit}


def evaluate_acquisition(before, after, mode):
    pairs = list(zip(before, after))
    if any((a["window"], a["seed"]) != (b["window"], b["seed"]) for a, b in pairs) or len(before) != len(after):
        raise ValueError("unpaired acquisition results")
    summary = {"all_injected_attempts" if mode in LOSS_MODES else "all_attempts": len(pairs)}
    if mode in LOSS_MODES:
        summary["pre_loss_active"] = {arm: rate(rows, "active_before_loss") for arm, rows in zip(ARMS, (before, after))}
        summary["pre_loss_correct"] = {arm: rate(rows, "pre_loss_correct") for arm, rows in zip(ARMS, (before, after))}
        summary["injected_first_fix"] = {arm: summarize_acquisition(rows) for arm, rows in zip(ARMS, (before, after))}
        pairs = [(a, b) for a, b in pairs if a["active_before_loss"] and b["active_before_loss"]]
        summary["matched_pre_loss_active_attempts"] = len(pairs)
        if mode == "recovery_controlled":
            pairs = [(a, b) for a, b in pairs if a["pre_loss_correct"] and b["pre_loss_correct"]]
            summary["matched_pre_loss_correct_attempts"] = len(pairs)
    for index, arm in enumerate(ARMS):
        rows = [pair[index] for pair in pairs]
        summary[arm] = summarize_acquisition(rows)
        if mode in LOSS_MODES:
            summary[arm]["reacquired"] = sum(row["first_fix_m"] is not None for row in rows)
            summary[arm]["first_reacquired_within3m"] = sum(
                row["first_fix_error_m"] is not None and row["first_fix_error_m"] <= 3 for row in rows)
    summary["paired_session_bootstrap"] = {
        field: paired_interval(pairs, field) for field in ("within1m_at10", "unique10", "wrong20", "nofix10")
    }
    return summary


def evaluator(args, command):
    env = dict(os.environ, SWIFT_DETERMINISTIC_HASHING="1")
    with EVAL_SLOTS:
        res = subprocess.run([str(args.eval), *command], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             check=False, timeout=args.eval_timeout_s)
    if res.returncode != 0:
        raise ValueError(f"evaluator exited with status {res.returncode}")


def in_parallel(calls):
    """Run zero-argument calls on threads and return results in call order (EVAL_SLOTS caps processes)."""
    calls = list(calls)
    if JOBS <= 1 or len(calls) <= 1:
        return [call() for call in calls]
    with ThreadPoolExecutor(max_workers=len(calls)) as pool:
        return list(pool.map(lambda call: call(), calls))


def replay_mode(args, cohort, trials, mode, temp):
    map_mode = "fusion" if cohort.label.startswith("public/") else "production"

    def arm_variant(index, arm):
        track = temp / f"{mode}-{arm}.csv"
        sample = temp / f"{mode}-{arm}-field.json"
        flags = ["--cold-sequence", args.candidate_sequence if index else args.baseline_sequence]
        if args.sequence_retrieval_diagnostics:
            flags += ["--sequence-retrieval-diagnostics"]
        if mode == "tracking":
            flags += ["--oracle-start", "--start-heading", "unknown"]
        else:
            flags += ["--blind-track"]
        if mode in LOSS_MODES:
            flags += ["--reset-at-ms", str(WINDOW_EPOCH_MS)]
        if mode == "recovery_controlled":
            flags += ["--recovery-warm-start"]
        evaluator(args, ["--map", str(cohort.map_path), "--build", ",".join(map(str, cohort.build)),
                         "--test", str(temp / mode), "--runs", str(args.seeds),
                         "--track-out", str(track), "--field-out", str(sample),
                         "--map-build", map_mode, *BASIC_FLAGS, *geometry_flags(cohort, args.legacy_ilc_rooms), *flags])
        updates = load_track(track)
        expected = {(trial.name, seed) for trial in trials for seed in range(1, args.seeds + 1)}
        if set(updates) != expected:
            raise ValueError("missing or unmatched evaluator tracks")
        return updates, coverage_sampler(sample)

    return in_parallel([lambda index=index, arm=arm: arm_variant(index, arm) for index, arm in enumerate(ARMS)])


@dataclass(frozen=True)
class Cohort:
    label: str
    source: str
    map_path: Path
    build: tuple[Path, ...]
    tests: tuple[Path, ...]
    mask: CorridorMask | None = None
    mask_source: str | None = None
    unavailable: str | None = None


def private_mask(args, label, map_path):
    obj = map_root(map_path)
    if args.office_corridor is not None and label == args.office_site:
        try:
            width, height = float(obj["width"]), float(obj["height"])
            groups = geojson_corridors(args.office_corridor)
            if not (math.isfinite(width) and math.isfinite(height) and width > 0 and height > 0):
                return None, "invalid_corridor_mask_frame"
            if any(not (0 <= x <= width and 0 <= y <= height)
                   for group in groups for unit in group for x, y in unit.poly):
                return None, "invalid_corridor_mask_frame"
        except (KeyError, TypeError, ValueError, OSError):
            return None, "invalid_corridor_mask_frame"
        return CorridorMask(groups), "explicit_geojson"
    units = labeled_corridors(obj)
    if units:
        return CorridorMask([[unit] for unit in units]), "map_labeled_corridors"
    bands = passage_bands(obj)
    if bands:
        return CorridorMask([[unit] for unit in bands]), "authored_passage_width"
    return None, None


def discover(args):
    if args.sealed_office_sessions is not None:
        base = args.work / "private"
        label = args.office_site
        path = base / label
        manifest = base / "manifest.json"
        site = next((item for item in read_json(manifest) if item.get("label") == label), None) if manifest.is_file() else None
        name = f"private/{label}/sealed-companion"
        source = "synchronized_arkit_companion"
        map_path = path / "map.json"
        if site is None or not map_path.is_file():
            yield Cohort(name, source, map_path, (), (), unavailable="prepared_sealed_office_missing")
            return
        available_builds = set(members(site, "build"))
        builds = args.sealed_office_builds
        available = set(members(site, "office"))
        selected = args.sealed_office_sessions
        if not set(builds) <= available_builds or set(selected) & available_builds or not set(selected) <= available:
            yield Cohort(name, source, map_path, (), (), unavailable="invalid_sealed_office_split")
            return
        mask, mask_source = private_mask(args, label, map_path)
        yield Cohort(name, source, map_path, tuple(path / "build" / n for n in builds),
                     tuple(path / "office" / n for n in selected), mask, mask_source,
                     unavailable=None if mask is not None else mask_source or "no_corridor_mask")
        return
    base = args.work / "public" / "ilc-imu"
    manifest = base / "manifest.json"
    if manifest.is_file() and (base / "map.json").is_file():
        info = read_json(manifest)
        builds, tests = members(info, "build"), members(info, "test")
        if set(builds) & set(tests) or info.get("drift") != "imu":
            raise ValueError("public input must be the prepared held-out ILC real IMU split")
        yield Cohort("public/ilc-imu", "independent_waypoint_interpolation", base / "map.json",
                     tuple(base / "build" / name for name in builds), tuple(base / "test" / name for name in tests))
    else:
        yield Cohort("public/ilc-imu", "independent_waypoint_interpolation", base / "map.json", (), (),
                     unavailable="prepared_public_inputs_missing")
    base = args.work / "private"
    manifest = base / "manifest.json"
    if not manifest.is_file():
        yield Cohort("private/corridor", "anchor_aligned_arkit", base / "map.json", (), (),
                     unavailable="prepared_private_inputs_missing")
        return
    for site in sorted(read_json(manifest), key=lambda item: str(item.get("label"))):
        label = site.get("label", "")
        if not re.fullmatch(r"site-[0-9a-f]{6,12}", label):
            continue
        map_path = base / label / "map.json"
        if not map_path.is_file():
            continue
        build = tuple(base / label / "build" / name for name in members(site, "build"))
        if not build:
            continue
        mask, source = private_mask(args, label, map_path)
        if mask is None:
            yield Cohort(f"private/{label}/corridor", "anchor_aligned_arkit", map_path, (), (),
                         unavailable=source or "no_corridor_mask")
            continue
        # One fixed held-out survey per site for PRs. The night tier adds another independent fold.
        surveyed = [path for path in build if all((path / name).is_file() for name in ("arkit_pose.csv", "anchors.csv", "imu.csv"))]
        if len(build) >= 2 and surveyed:
            all_folds = args.all_survey_folds or (args.all_office_survey_folds and label == args.office_site)
            count = 0 if all_folds else (1 if args.tier == "pr" else 2)
            held = choose_spread(surveyed, count)
            for index, path in enumerate(held, 1):
                yield Cohort(f"private/{label}/survey-{index}", "anchor_aligned_arkit", map_path,
                             tuple(other for other in build if other != path), (path,), mask, source)
        blind = tuple(base / label / "office" / name for name in members(site, "office")
                      if name not in {path.name for path in build})
        if blind and args.include_office_companion:
            yield Cohort(f"private/{label}/companion", "synchronized_arkit_companion", map_path, build, blind, mask, source)
        if not surveyed and not blind:
            yield Cohort(f"private/{label}/corridor", "anchor_aligned_arkit", map_path, build, (), mask, source,
                         unavailable="no_held_out_reference")


def session_references(args, cohort, temp):
    if cohort.source == "anchor_aligned_arkit":
        output = temp / "reference.csv"
        evaluator(args, ["--map", str(cohort.map_path), "--test", ",".join(map(str, cohort.tests)), "--reference-out", str(output)])
        supplied = reference_groups(output, "session")
    else:
        supplied = {directory.name: reference_groups(directory / "truth.csv").get(None, ())
                    for directory in cohort.tests if (directory / "truth.csv").is_file()}
    counts = Counter()
    sessions = []
    for directory in cohort.tests:
        refs = supplied.get(directory.name, ())
        if not refs:
            counts["missing_reference"] += 1
            continue
        if cohort.mask is not None:
            refs = tuple(part for ref in refs for part in cohort.mask.clip(ref))
        if not refs:
            counts["outside_corridor"] += 1
            continue
        session = make_session(cohort.label, cohort.source, directory, refs)
        sessions.append(session)
    return sessions, dict(counts)


def run_cohort(args, cohort, temp):
    scope = "public_full_reference" if cohort.label.startswith("public/") else "private_corridor_only"
    result = {"cohort": cohort.label, "reference_source": cohort.source, "scope": scope,
              "walkability": "rooms" if geometry_flags(cohort, args.legacy_ilc_rooms) else "floor_union",
              "corridor_mask_source": cohort.mask_source, "build_sessions": len(cohort.build),
              "held_out_sessions": len(cohort.tests)}
    if cohort.unavailable:
        return {**result, "status": "unavailable", "reason": cohort.unavailable}
    sessions, exclusions = session_references(args, cohort, temp)
    result["excluded_sessions"] = exclusions
    if not sessions:
        return {**result, "status": "unavailable", "reason": "no_eligible_reference_session"}
    geometry = TrackingGeometry(cohort.map_path, sessions, cohort.mask)
    trials = defaultdict(list)
    obj = map_root(cohort.map_path)
    bounds = (float(obj["width"]), float(obj["height"])) if "width" in obj and "height" in obj else None
    for session in sessions:
        for index, (ref, mode, start, end) in enumerate(choose_trials(session, args.limit, bounds), 1):
            trial = Trial(f"{session.label}-{index}", session, ref, mode, start, end)
            trials[mode].append(trial)
            write_trial(trial, temp / mode / trial.name)
    result["status"] = "completed"
    result["tracking"] = {}
    result["attempts"] = []
    # Replay every mode up front (in parallel when --jobs > 1), then score in the fixed MODES order.
    ready = [mode for mode in MODES if trials[mode]]
    replayed = dict(zip(ready, in_parallel(
        [lambda mode=mode: replay_mode(args, cohort, trials[mode], mode, temp) for mode in ready])))
    for mode in MODES:
        current = trials[mode]
        if not current:
            result[mode] = {"status": "unavailable", "reason": "no_eligible_windows"}
            continue
        variants = replayed[mode]
        strata = TRACK_STRATA if mode == "tracking" else ("turn",) if mode == "cold" else ()
        plans = {trial.name: tuple(tracking_plan(trial, geometry)) for trial in current} if strata else {}
        scored = []
        tracking = []
        for arm, (updates, has_support) in zip(ARMS, variants):
            aggregate = defaultdict(list)
            contributing = defaultdict(set)
            rows = []
            for trial in current:
                for seed in range(1, args.seeds + 1):
                    original = [replace(item, t_ms=item.t_ms - trial.offset) for item in updates[trial.name, seed]]
                    if strata:
                        samples = tracking_scores(plans[trial.name], trial, original)
                        for stratum in strata:
                            values = samples[stratum]
                            aggregate[stratum].extend(values)
                            if values:
                                contributing[stratum].add(trial.session.label)
                    if mode != "tracking":
                        rows.append({**score_trial(trial, original, has_support), "seed": seed, "arm": arm})
            scored.append(rows)
            tracking.append({stratum: {**tracking_metrics(aggregate[stratum]), "sessions": len(contributing[stratum])}
                             for stratum in strata})
            result["attempts"].extend(rows)
        for stratum in strata:
            baseline, candidate = (arm[stratum] for arm in tracking)
            key = f"cold_{stratum}" if mode == "cold" else stratum
            result["tracking"][key] = {"existing": baseline, "candidate": candidate,
                                       **tracking_gate(baseline, candidate, baseline["points"])}
        if mode != "tracking":
            result[mode] = evaluate_acquisition(*scored, mode)
    return result


def private_summaries(cohorts):
    grouped = defaultdict(list)
    for cohort in cohorts:
        if cohort.get("scope") == "private_corridor_only" and cohort["status"] == "completed":
            key = (cohort["cohort"].rsplit("/", 1)[0], cohort["reference_source"], cohort["corridor_mask_source"])
            grouped[key].extend(cohort["attempts"])
    summaries = []
    for (venue, source, mask), rows in sorted(grouped.items()):
        entry = {"venue": venue, "reference_source": source, "corridor_mask_source": mask}
        for mode in ("cold", *LOSS_MODES):
            before, after = ([row for row in rows if row["mode"] == mode and row["arm"] == arm] for arm in ARMS)
            entry[mode] = evaluate_acquisition(before, after, mode)
        summaries.append(entry)
    return summaries


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", type=Path, required=True, help="prepared Lab datasets")
    parser.add_argument("--eval", type=Path, required=True, help="hpass-eval with acceptance track support")
    parser.add_argument("--out", type=Path, required=True, help="aggregate and pseudonymous window JSON")
    parser.add_argument("--candidate-sequence", choices=("1", "2", "3", "4", "5"), default="1")
    parser.add_argument("--baseline-sequence", choices=("0", "4"), default="0",
                        help="mode 4 isolates handoff under the same experimental global reset")
    parser.add_argument("--sequence-retrieval-diagnostics", action="store_true",
                        help="record endpoint counts and retrieval state at scoring checkpoints")
    parser.add_argument("--legacy-ilc-rooms", action="store_true",
                        help="reproduce historical ILC runs that classified floor rectangles as rooms")
    parser.add_argument("--tier", choices=("pr", "nightly"), default="pr")
    parser.add_argument("--seeds", type=int, default=3)
    parser.add_argument("--max-starts-per-session", type=int, help="per mode, 0 runs the full 2 m lattice")
    parser.add_argument("--all-survey-folds", action="store_true", help="run private leave-one-survey-out on every eligible route")
    parser.add_argument("--all-office-survey-folds", action="store_true", help="run every survey fold of --office-site only")
    parser.add_argument("--office-site", default="site-f54b0f", help="prepared site label for explicit GeoJSON")
    parser.add_argument("--office-corridor", type=Path, help="office corridor GeoJSON in map centimeters")
    companion = parser.add_mutually_exclusive_group()
    companion.add_argument("--include-office-companion", action="store_true", help="also score unsealed companion sessions for exploration")
    companion.add_argument("--sealed-office-manifest", type=Path, help="JSON with frozen 'build' and 'test' arrays of prepared session names")
    parser.add_argument("--only", help="evaluate cohorts whose label contains this string")
    parser.add_argument("--eval-timeout-s", type=int, default=1800)
    parser.add_argument("--jobs", type=int, default=1, help="hpass-eval processes to run at once (CI: one per core)")
    parser.add_argument("--require-public", action="store_true", help="fail on missing or incomplete public replay infrastructure")
    parser.add_argument("--fail-on-regression", action="store_true", help="fail for tracked regressions or incomplete required public run")
    args = parser.parse_args(argv)
    if args.baseline_sequence == "4" and (args.candidate_sequence not in ("3", "5") or args.sealed_office_manifest):
        parser.error("mode 4 is an exploratory reset control for candidate 3 or 5")
    args.sealed_office_sessions = None
    if args.sealed_office_manifest is not None:
        if args.office_corridor is None or args.only is not None or args.require_public:
            parser.error("sealed office replay requires an approved corridor and runs only the frozen office split")
        try:
            serialized = args.sealed_office_manifest.read_bytes()
            data = json.loads(serialized)
            if not isinstance(data, dict) or any(not isinstance(data.get(key), list) for key in ("build", "test")):
                raise ValueError("manifest must have build and test arrays")
            builds, selected = (members(data, key) for key in ("build", "test"))
            if not builds or not selected or len(builds) != len(data["build"]) or len(selected) != len(data["test"]):
                raise ValueError("invalid sealed membership")
            args.sealed_office_builds, args.sealed_office_sessions = builds, selected
            args.sealed_office_hash = hashlib.sha256(serialized).hexdigest()
        except (OSError, TypeError, ValueError) as exc:
            parser.error(f"invalid sealed office manifest ({type(exc).__name__})")
    if args.seeds <= 0 or args.eval_timeout_s <= 0 or args.jobs <= 0 or (args.max_starts_per_session is not None and args.max_starts_per_session < 0):
        parser.error("use positive seeds, timeout and jobs, and a nonnegative start cap")
    if not args.eval.is_file():
        parser.error("hpass-eval executable is missing")
    args.eval = args.eval.resolve()
    args.limit = args.max_starts_per_session if args.max_starts_per_session is not None else (2 if args.tier == "pr" else 6)
    report = {"version": 1, "tier": args.tier, "seeds": args.seeds, "start_spacing_m": START_SPACING_CM / 100,
              "stage": "sealed_office" if args.sealed_office_sessions is not None else "exploratory",
              "max_starts_per_session_per_mode": args.limit, "paired_arms": ARMS,
              "baseline_sequence": args.baseline_sequence, "candidate_sequence": args.candidate_sequence,
              "sequence_retrieval_diagnostics": args.sequence_retrieval_diagnostics,
              "state_max_age_ms": MAX_STATE_AGE_MS, "reference_max_gap_ms": MAX_REF_GAP_MS,
              "recovery_lead_ms": LOSS_MODES, "cohorts": []}
    if args.sealed_office_sessions is not None:
        report["sealed_office_manifest_sha256"] = args.sealed_office_hash
    global EVAL_SLOTS, JOBS
    JOBS, EVAL_SLOTS = args.jobs, threading.BoundedSemaphore(args.jobs)

    def replay_cohort(cohort):
        with tempfile.TemporaryDirectory(prefix="hpass-cold-replay-") as directory:
            try:
                result = run_cohort(args, cohort, Path(directory))
            except (OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired) as failure:
                reason = str(failure) if isinstance(failure, ValueError) and str(failure).startswith("evaluator exited") else type(failure).__name__
                result = {"cohort": cohort.label, "status": "error", "reason": reason}
        print(f"[cold-replay] {cohort.label} {result['status']}", flush=True)
        return result

    cohorts = [cohort for cohort in discover(args) if not (args.only and args.only not in cohort.label)]
    report["cohorts"].extend(in_parallel([lambda cohort=cohort: replay_cohort(cohort) for cohort in cohorts]))
    regressions = [(entry["cohort"], stratum) for entry in report["cohorts"]
                   for stratum, values in entry.get("tracking", {}).items() if values.get("status") == "regression"]
    failed = [entry["cohort"] for entry in report["cohorts"] if entry["status"] == "error"
              or (entry["cohort"].startswith("public/") and entry["status"] != "completed")]
    report["tracking_regressions"] = regressions
    report["failed_cohorts"] = failed
    report["private_corridor_site_summaries"] = private_summaries(report["cohorts"])
    sealed_incomplete = False
    if args.sealed_office_sessions is not None:
        entry = report["cohorts"][0]
        cold = entry.get("cold", {}).get("existing", {})
        recovery = entry.get("recovery_controlled", {}).get("existing", {})
        turning = entry.get("tracking", {}).get("cold_turn", {})
        missing = [label for label, present in (
            ("cold_within1m_at10", cold.get("within1m_at10", {}).get("n")),
            ("cold_wrong20", cold.get("wrong20", {}).get("n")),
            ("controlled_recovery_within1m_at10", recovery.get("within1m_at10", {}).get("n")),
            ("cold_turn_tracking", turning.get("status") in ("within_tolerance", "regression")),
        ) if not present]
        report["sealed_missing_metrics"] = missing
        sealed_incomplete = bool(missing)
    args.out.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    public_complete = any(entry["cohort"] == "public/ilc-imu" and entry["status"] == "completed"
                          and entry.get("cold", {}).get("all_attempts", 0)
                          and entry.get("reacquisition", {}).get("all_injected_attempts", 0)
                          and entry.get("recovery_controlled", {}).get("all_injected_attempts", 0)
                          and entry.get("tracking", {}).get("all", {}).get("existing", {}).get("points", 0)
                          for entry in report["cohorts"])
    return int(not report["cohorts"] or sealed_incomplete or (args.require_public and not public_complete)
               or (args.fail_on_regression and bool(regressions or failed)))


if __name__ == "__main__":
    raise SystemExit(main())
