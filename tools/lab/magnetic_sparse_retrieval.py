"""Frozen whole-pool retrieval over public ILC build-waypoint cells using archived causal features."""

import argparse
from collections import defaultdict
from dataclasses import asdict
import json
import math
from pathlib import Path
from statistics import mean, median

import cold_start_replay as replay
import magnetic_edge_repeatability as archive
import magnetic_waypoint_repeatability as waypoint


FOLDS = range(5)
RADII_CM = (100, 300)
TOP_K = (1, 3, 5)
EXPECTED_GEOMETRY_COUNTS = [294, 307, 300, 287, 294]
EXPECTED_GEOMETRY_SUPPORT = {100: 615, 300: 666}


def cell(point):
    return math.floor(point.x_cm / 100), math.floor(point.y_cm / 100)


def center(tile):
    return (tile[0] + .5) * 100, (tile[1] + .5) * 100


def by_fold(sessions):
    groups = {fold: [] for fold in FOLDS}
    for name, points in sessions.items():
        groups[waypoint.fold(name)].extend(points)
    return groups


def geometry_cells(groups, held_fold):
    return {cell(p) for fold, points in groups.items() if fold != held_fold for p in points}


def geometry(groups):
    support = dict.fromkeys(RADII_CM, 0)
    folds = []
    for fold, queries in groups.items():
        candidates = geometry_cells(groups, fold)
        centers = [center(c) for c in candidates]
        coverage = {radius: sum(any(math.dist(p.position, c) <= radius for c in centers) for p in queries)
                    for radius in RADII_CM}
        for radius, n in coverage.items():
            support[radius] += n
        folds.append({"fold": fold, "query_waypoints": len(queries), "query_sessions": len({p.session for p in queries}),
                      "candidate_cells": len(candidates), "supported_queries": coverage})
    return {"folds": folds, "supported_queries": support}


def median_components(features):
    return {channel: median(f[channel] for f in features) for channel in ("vertical", "horizontal")}


def fingerprints(groups, held_fold, features):
    within_session = defaultdict(list)
    for fold, points in groups.items():
        if fold == held_fold:
            continue
        for point in points:
            value = features[point.feature_key]
            if value["status"] == "available":
                within_session[cell(point), point.session].append(value)
    across_sessions = defaultdict(list)
    for (tile, _), values in within_session.items():
        across_sessions[tile].append(median_components(values))
    return {tile: median_components(values) for tile, values in across_sessions.items()}, len({s for _, s in within_session})


def random_hit(candidate_count, supported_count, k):
    retrieved = min(candidate_count, k)
    if not retrieved or not supported_count:
        return 0.0
    return 1 - math.comb(candidate_count - supported_count, retrieved) / math.comb(candidate_count, retrieved)


def score_query(point, feature, candidates):
    available = feature["status"] == "available"
    ranked = sorted(((waypoint.feature_distance(feature, magnetic), tile) for tile, magnetic in candidates.items()),
                    key=lambda row: (row[0], row[1][1], row[1][0])) if available else []
    distances = [math.dist(point.position, center(tile)) for _, tile in ranked]
    all_distances = distances if available else [math.dist(point.position, center(tile)) for tile in candidates]
    radii = {}
    for radius in RADII_CM:
        count = sum(distance <= radius for distance in all_distances)
        first_rank = next((i for i, distance in enumerate(distances, 1) if distance <= radius), None)
        radii[radius] = {"candidate_centers_in_radius": count, "first_rank": first_rank, "top": {}}
        for k in TOP_K:
            radii[radius]["top"][k] = {
                "observed": first_rank is not None and first_rank <= k,
                "random_expectation": random_hit(len(candidates), count, k) if available else 0.0,
            }
    return {"session": point.session, "fold": waypoint.fold(point.session), "timestamp_ms": point.timestamp_ms,
            "ordinal": point.ordinal, "position_cm": point.position, "feature_status": feature["status"],
            "candidate_cells": len(candidates), "radii": radii,
            "top_five": [{"cell": tile, "error_ut": score} for score, tile in ranked[:5]]}


def rates(rows, radius, k):
    by_session = defaultdict(list)
    for row in rows:
        by_session[row["session"]].append(row["radii"][radius]["top"][k])
    observed = sum(row["radii"][radius]["top"][k]["observed"] for row in rows)
    expected = sum(row["radii"][radius]["top"][k]["random_expectation"] for row in rows)
    session_observed = [mean(v["observed"] for v in values) for values in by_session.values()]
    session_expected = [mean(v["random_expectation"] for v in values) for values in by_session.values()]
    return {"n": len(rows), "query_sessions": len(by_session), "hits": observed, "expected_hits": expected,
            "observed_rate": observed / len(rows) if rows else None, "expected_rate": expected / len(rows) if rows else None,
            "equal_session_observed_rate": mean(session_observed) if rows else None,
            "equal_session_expected_rate": mean(session_expected) if rows else None}


def summarize(rows):
    available = [row for row in rows if row["feature_status"] == "available"]
    return [{
        "radius_cm": radius, "k": k, "all_planned": rates(rows, radius, k),
        "feature_available": rates(available, radius, k),
        "available_and_supported": rates(
            [row for row in available if row["radii"][radius]["candidate_centers_in_radius"] > 0], radius, k),
    } for radius in RADII_CM for k in TOP_K]


def evaluate(groups, features):
    all_rows, folds = [], []
    for fold, queries in groups.items():
        candidates, donors = fingerprints(groups, fold, features)
        rows = [score_query(point, features[point.feature_key], candidates) for point in queries]
        all_rows.extend(rows)
        folds.append({"fold": fold, "candidate_cells": len(candidates), "donor_sessions": donors, "metrics": summarize(rows)})
    return {"folds": folds, "pooled": summarize(all_rows)}, all_rows


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", type=Path, required=True)
    parser.add_argument("--features", type=Path, help="frozen round-5 raw JSON")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--raw-out", type=Path, help="per-query public results and exact random-hit expectations")
    parser.add_argument("--geometry-only", action="store_true", help="check geometry without opening magnetic features")
    args = parser.parse_args(argv)
    if not args.geometry_only and not args.features:
        parser.error("--features is required to score the frozen retrieval")
    base = (args.work / "public" / "ilc-imu").resolve()
    data = (base / "manifest.json").read_bytes()
    manifest = json.loads(data)
    builds = replay.members(manifest, "build")
    if manifest.get("drift") != "imu" or set(builds) & set(replay.members(manifest, "test")):
        parser.error("use the prepared public ILC real IMU build split")
    sessions = {name: waypoint.read_waypoints(base / "build" / name) for name in builds}
    groups = by_fold(sessions)
    planned = geometry(groups)
    if (len(sessions) != 101 or sum(map(len, sessions.values())) != 788
        or [fold["candidate_cells"] for fold in planned["folds"]] != EXPECTED_GEOMETRY_COUNTS
        or planned["supported_queries"] != EXPECTED_GEOMETRY_SUPPORT):
        parser.error("public build-only geometry differs from the frozen design")
    plan = json.dumps([{"fold": fold, "queries": [asdict(p) for p in points],
                        "candidate_cells": sorted(geometry_cells(groups, fold), key=lambda tile: (tile[1], tile[0]))}
                       for fold, points in groups.items()], sort_keys=True, allow_nan=False)
    report = {"cohort": "public/ilc-imu/build", "build_sessions": len(sessions), "planned_queries": 788,
              "manifest_sha256": waypoint.sha256(data), "geometry_plan_sha256": waypoint.sha256(plan.encode()),
              "geometry": planned}
    if not args.geometry_only:
        features = args.features.read_bytes()
        scores, rows = evaluate(groups, archive.unpack_features(features, sessions))
        report.update(feature_artifact_sha256=waypoint.sha256(features), results=scores)
        if args.raw_out:
            args.raw_out.write_text(json.dumps(rows, allow_nan=False), encoding="utf-8")
    args.out.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
