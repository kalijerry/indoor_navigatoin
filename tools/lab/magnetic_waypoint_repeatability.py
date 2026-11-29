"""Frozen cross-session magnetic repeatability audit on the public ILC build split."""

import argparse
from collections import Counter, defaultdict
import csv
from dataclasses import asdict, dataclass
import hashlib
import json
import math
from pathlib import Path
from statistics import mean, median, quantiles
from tempfile import TemporaryDirectory

import cold_start_replay as replay


EXPECTED = {"build_sessions": 101, "waypoints": 788, "near_queries": 615, "matched_queries": 518,
            "matched_query_sessions": 93, "matched_pairs": 773}


@dataclass(frozen=True)
class Waypoint:
    session: str
    timestamp_ms: int
    ordinal: int
    x_cm: float
    y_cm: float

    @property
    def position(self):
        return self.x_cm, self.y_cm

    @property
    def feature_key(self):
        return self.session, self.timestamp_ms


@dataclass(frozen=True)
class Pair:
    query: Waypoint
    near: Waypoint
    remote: Waypoint
    near_cm: float
    remote_cm: float


def fold(identifier):
    return int(hashlib.sha256(identifier.encode()).hexdigest()[:8], 16) % 5


def read_waypoints(directory):
    with (directory / "anchors.csv").open(newline="", encoding="utf-8-sig") as stream:
        result = []
        for index, row in enumerate(csv.DictReader(stream)):
            if row["kind"] not in ("start", "reanchor"):
                continue
            waypoint = Waypoint(directory.name, int(row["t_ms"]), index, float(row["map_x_cm"]), float(row["map_y_cm"]))
            if not all(map(math.isfinite, waypoint.position)):
                raise ValueError(f"nonfinite surveyed waypoint in {directory.name}")
            result.append(waypoint)
    return result


def freeze_plan(sessions):
    groups = {name: fold(name) for name in sessions}
    near_queries = set()
    near_opportunities = 0
    pairs = []
    for session, points in sessions.items():
        donors = [group for donor, group in sessions.items() if groups[donor] != groups[session] and group]
        for query in points:
            for donor in donors:
                distances = [(math.dist(query.position, p.position), p) for p in donor]
                near_cm, near = min(distances, key=lambda item: (item[0], item[1].timestamp_ms, item[1].ordinal))
                if near_cm > 100:
                    continue
                near_queries.add(query)
                near_opportunities += 1
                controls = [item for item in distances if 500 <= item[0] <= 1000]
                if not controls:
                    continue
                remote_cm, remote = min(controls, key=lambda item: (abs(item[0] - 750), item[1].timestamp_ms, item[1].ordinal))
                pairs.append(Pair(query, near, remote, near_cm, remote_cm))
    queries = {pair.query for pair in pairs}
    query_sessions = {p.session for p in queries}
    donor_sessions = {pair.near.session for pair in pairs}
    waypoints = sum(map(len, sessions.values()))
    counts = {
        "build_sessions": len(sessions), "waypoints": waypoints, "near_queries": len(near_queries),
        "matched_queries": len(queries), "matched_query_sessions": len(query_sessions), "matched_pairs": len(pairs),
        "near_query_sessions": len({q.session for q in near_queries}), "matched_donor_sessions": len(donor_sessions),
        "query_donor_session_overlap": len(query_sessions & donor_sessions),
        "no_near_queries": waypoints - len(near_queries), "near_without_matched_remote_queries": len(near_queries - queries),
        "near_donor_opportunities": near_opportunities, "near_donor_without_remote": near_opportunities - len(pairs),
        "folds": [{"fold": i, "sessions": sum(g == i for g in groups.values()),
                   "waypoints": sum(len(sessions[s]) for s, g in groups.items() if g == i)} for i in range(5)],
    }
    return pairs, counts


def distribution(values):
    values = list(values)
    if not values:
        return {"n": 0, "min": None, "p25": None, "median": None, "p75": None, "max": None}
    q1, _, q3 = quantiles(values, n=4, method="inclusive") if len(values) > 1 else values * 3
    return {"n": len(values), "min": min(values), "p25": q1, "median": median(values), "p75": q3, "max": max(values)}


def feature_distance(a, b):
    return math.hypot(a["vertical"] - b["vertical"], a["horizontal"] - b["horizontal"]) / math.sqrt(2)


def evaluate(pairs, samples, waypoints):
    queries = defaultdict(list)
    missing = Counter()
    role_statuses = defaultdict(Counter)
    role_points = defaultdict(set)
    all_results = []
    for pair in pairs:
        roles = (("query", pair.query), ("near", pair.near), ("remote", pair.remote))
        features = [samples[p.feature_key] for _, p in roles]
        excluded = []
        for (role, waypoint), feature in zip(roles, features, strict=True):
            status = feature["status"]
            role_statuses[role][status] += 1
            role_points[role].add(waypoint)
            if status != "available":
                excluded.append(f"{role}:{status}")
        if excluded:
            missing["|".join(excluded)] += 1
            continue
        near = feature_distance(features[0], features[1])
        remote = feature_distance(features[0], features[2])
        delta = remote - near
        credit = 1 if near < remote else 0.5 if near == remote else 0
        queries[pair.query].append((pair.near.session, delta, credit))
        all_results.append({"pair": asdict(pair), "near_ut": near, "remote_ut": remote, "delta_ut": delta, "win_credit": credit})
    sessions = defaultdict(list)
    for query, scores in queries.items():
        sessions[query.session].append((median(delta for _, delta, _ in scores), mean(credit for _, _, credit in scores), scores))
    session_rows = [{
        "session": name, "fold": fold(name), "queries": len(rows), "pairs": sum(len(scores) for _, _, scores in rows),
        "donor_sessions": len({donor for _, _, scores in rows for donor, _, _ in scores}),
        "median_delta_ut": median(delta for delta, _, _ in rows), "mean_win_share": mean(wins for _, wins, _ in rows),
    } for name, rows in sorted(sessions.items())]
    deltas = [r["median_delta_ut"] for r in session_rows]
    wins = [r["mean_win_share"] for r in session_rows]
    donors = {result["pair"]["near"]["session"] for result in all_results}
    available = [samples[waypoint.feature_key] for waypoint in waypoints]
    plan_queries = {pair.query for pair in pairs}
    plan_query_sessions = {query.session for query in plan_queries}
    return {
        "feature_statuses": dict(Counter(f["status"] for f in available)),
        "sessions_with_available_features": len({p.session for p, f in zip(waypoints, available, strict=True)
                                                  if f["status"] == "available"}),
        "available_feature_age_ms": distribution(f["timestampMs"] - f["sampleMs"] for f in available if f["status"] == "available"),
        "pair_role_statuses": {role: dict(counts) for role, counts in role_statuses.items()},
        "unique_waypoint_statuses_by_role": {
            role: dict(sorted(Counter(samples[p.feature_key]["status"] for p in points).items()))
            for role, points in role_points.items()
        },
        "excluded_pair_status_combinations": dict(missing),
        "excluded_pairs": sum(missing.values()),
        "matched_queries_without_scored_pairs": len(plan_queries - queries.keys()),
        "matched_query_sessions_without_scored_pairs": len(plan_query_sessions - sessions.keys()),
        "scored_pairs": len(all_results), "scored_queries": len(queries), "scored_query_sessions": len(sessions),
        "scored_donor_sessions": len(donors), "query_donor_session_overlap": len(sessions.keys() & donors),
        "primary": {
            "median_session_delta_ut": median(deltas) if deltas else None,
            "mean_session_win_share": mean(wins) if wins else None,
            "session_delta_distribution_ut": distribution(deltas),
            "session_win_share_distribution": distribution(wins),
            "session_delta_counts": {"positive": sum(x > 0 for x in deltas), "negative": sum(x < 0 for x in deltas),
                                     "tied": sum(x == 0 for x in deltas)},
            "session_win_share_counts": {"above_half": sum(x > .5 for x in wins), "below_half": sum(x < .5 for x in wins),
                                         "tied": sum(x == .5 for x in wins)},
        },
        "pooled_pairs_descriptive": {
            key: distribution(result[key] for result in all_results) for key in ("near_ut", "remote_ut", "delta_ut")
        } | {"win_share": mean(row["win_credit"] for row in all_results) if all_results else None},
        "by_session": session_rows,
    }, all_results


def sha256(content):
    return hashlib.sha256(content).hexdigest()


def extract(args, base, sessions):
    requested = [{"id": session, "directory": str(base / "build" / session),
                  "timestampsMs": sorted({p.timestamp_ms for p in points})} for session, points in sessions.items()]
    with TemporaryDirectory(prefix="hpass-ilc-waypoint-repeatability-") as directory:
        request, output = Path(directory) / "timestamps.json", Path(directory) / "features.json"
        request.write_text(json.dumps(requested), encoding="utf-8")
        replay.evaluator(args, ["--magnetic-waypoint-in", str(request), "--magnetic-waypoint-out", str(output)])
        data = output.read_bytes()
    rows = json.loads(data)
    samples = {(row["id"], entry["timestampMs"]): entry for row in rows for entry in row["observations"]}
    if (set(samples) != {p.feature_key for group in sessions.values() for p in group}
        or len(rows) != len(sessions) or sum(len(row["observations"]) for row in rows) != len(samples)):
        raise ValueError("feature export did not match frozen timestamps")
    for sample in samples.values():
        if sample["status"] == "available" and (
            not 0 <= sample["timestampMs"] - sample["sampleMs"] <= 250
            or not all(math.isfinite(sample[key]) for key in ("vertical", "horizontal"))
        ):
            raise ValueError("invalid causal feature export")
    return samples, data


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", type=Path, required=True)
    parser.add_argument("--eval", type=Path)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--raw-out", type=Path, help="optional public feature and pairing records")
    parser.add_argument("--geometry-only", action="store_true", help="freeze pairs without opening sensor recordings")
    args = parser.parse_args(argv)
    if not args.geometry_only and args.eval is None:
        parser.error("--eval is required for feature scoring")
    base = (args.work / "public" / "ilc-imu").resolve()
    manifest_data = (base / "manifest.json").read_bytes()
    manifest = json.loads(manifest_data)
    identifiers = replay.members(manifest, "build")
    if manifest.get("drift") != "imu" or set(identifiers) & set(replay.members(manifest, "test")):
        parser.error("use the prepared public ILC real IMU holdout split")
    sessions = {name: read_waypoints(base / "build" / name) for name in identifiers}
    pairs, geometry = freeze_plan(sessions)
    mismatches = {k: (v, geometry[k]) for k, v in EXPECTED.items() if geometry[k] != v}
    if mismatches:
        parser.error(f"public build-only geometry differs from the frozen design: {mismatches}")
    plan = json.dumps([asdict(pair) for pair in pairs], sort_keys=True, allow_nan=False)
    report = {"cohort": "public/ilc-imu/build", "manifest_sha256": sha256(manifest_data),
              "geometry_plan_sha256": sha256(plan.encode()), "geometry": geometry}
    if not args.geometry_only:
        args.eval = args.eval.resolve()
        args.eval_timeout_s = 600
        samples, feature_data = extract(args, base, sessions)
        features, scored = evaluate(pairs, samples, [p for group in sessions.values() for p in group])
        report.update(evaluator_sha256=sha256(args.eval.read_bytes()), feature_export_sha256=sha256(feature_data),
                      results=features)
        if args.raw_out:
            args.raw_out.write_text(json.dumps({"geometry_plan": json.loads(plan), "features": json.loads(feature_data),
                                                "scored_pairs": scored}, allow_nan=False), encoding="utf-8")
    args.out.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
