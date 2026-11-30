"""Frozen public ILC temporal-edge repeatability using the round-5 causal waypoint features."""

import argparse
from collections import Counter, defaultdict
from dataclasses import asdict, dataclass
import json
import math
from pathlib import Path
from statistics import mean, median

import cold_start_replay as replay
import magnetic_waypoint_repeatability as waypoint


EXPECTED = {"build_sessions": 101, "waypoints": 788, "eligible_query_edges": 497, "near_queries": 44,
            "near_query_sessions": 32, "near_pairs": 56, "matched_queries": 27, "matched_query_sessions": 21,
            "matched_pairs": 34, "matched_donor_sessions": 16}
FEATURE_ARTIFACT_SHA256 = "823d39f4966aa0f2ec011ab1d30b1dc031ee20e8f237ed70441e9fc9ebd6ba02"
METHODS = ("absolute", "temporal")
ROLES = ("query_start", "query_end", "near_start", "near_end", "remote_start", "remote_end")


@dataclass(frozen=True)
class Edge:
    start: waypoint.Waypoint
    end: waypoint.Waypoint

    @property
    def vector(self):
        return self.end.x_cm - self.start.x_cm, self.end.y_cm - self.start.y_cm

    @property
    def length(self):
        return math.hypot(*self.vector)

    @property
    def midpoint(self):
        return (self.start.x_cm + self.end.x_cm) / 2, (self.start.y_cm + self.end.y_cm) / 2

    @property
    def ordinals(self):
        return {self.start.ordinal, self.end.ordinal}

    def oriented(self, reverse):
        return Edge(self.end, self.start) if reverse else self


@dataclass(frozen=True)
class Pair:
    query: Edge
    near: Edge
    remote: Edge
    near_reversed: bool
    remote_reversed: bool


def angle(a, b):
    x, y = a.vector
    u, v = b.vector
    return math.degrees(math.atan2(abs(x*v - y*u), x*u + y*v))


def choose_near(query, edges):
    choices = []
    for edge in edges:
        for reverse in (False, True):
            oriented = edge.oriented(reverse)
            worst = max(math.dist(query.start.position, oriented.start.position),
                        math.dist(query.end.position, oriented.end.position))
            if worst <= 100:
                choices.append(((worst, edge.start.timestamp_ms, edge.start.ordinal, reverse), oriented, reverse))
    return min(choices, key=lambda row: row[0])[1:] if choices else None


def choose_remote(query, edges, near):
    choices = []
    for edge in edges:
        separation = math.dist(query.midpoint, edge.midpoint)
        ratio = edge.length / query.length
        if (not 500 <= separation <= 1500 or not .65 <= ratio <= 1.35 or edge.ordinals & near.ordinals
            or any(math.dist(a.position, b.position) <= 100
                   for a in (edge.start, edge.end) for b in (query.start, query.end))):
            continue
        for reverse in (False, True):
            oriented = edge.oriented(reverse)
            bearing_error = angle(query, oriented)
            if bearing_error <= 60:
                order = (abs(ratio - 1), bearing_error, abs(separation - 1000),
                         edge.start.timestamp_ms, edge.start.ordinal, reverse)
                choices.append((order, oriented, reverse))
    return min(choices, key=lambda row: row[0])[1:] if choices else None


def freeze_plan(sessions):
    axes = {name: [Edge(a, b) for a, b in zip(points, points[1:]) if a.position != b.position]
            for name, points in sessions.items()}
    groups = {name: waypoint.fold(name) for name in axes}
    queries = [edge for edges in axes.values() for edge in edges if 300 <= edge.length <= 1500]
    near_queries = set()
    near_pairs = 0
    pairs = []
    for query in queries:
        for donor, edges in axes.items():
            if groups[donor] == groups[query.start.session]:
                continue
            near = choose_near(query, edges)
            if near is None:
                continue
            near_queries.add(query)
            near_pairs += 1
            remote = choose_remote(query, edges, near[0])
            if remote is not None:
                pairs.append(Pair(query, near[0], remote[0], near[1], remote[1]))
    matched = {pair.query for pair in pairs}
    query_sessions = {q.start.session for q in matched}
    donors = {pair.near.start.session for pair in pairs}
    return pairs, {
        "build_sessions": len(sessions), "waypoints": sum(map(len, sessions.values())),
        "eligible_query_edges": len(queries), "near_queries": len(near_queries),
        "near_query_sessions": len({q.start.session for q in near_queries}), "near_pairs": near_pairs,
        "matched_queries": len(matched), "matched_query_sessions": len(query_sessions),
        "matched_pairs": len(pairs), "matched_donor_sessions": len(donors), "query_donor_session_overlap": len(query_sessions & donors),
        "query_edges_without_near": len(queries) - len(near_queries),
        "near_queries_without_matched_remote": len(near_queries - matched), "near_pairs_without_matched_remote": near_pairs - len(pairs),
    }


def magnetic_change(begin, end):
    return {channel: end[channel] - begin[channel] for channel in ("vertical", "horizontal")}


def compare_edges(samples):
    start, end, near_start, near_end, remote_start, remote_end = samples
    absolute = (mean((waypoint.feature_distance(start, near_start), waypoint.feature_distance(end, near_end))),
                mean((waypoint.feature_distance(start, remote_start), waypoint.feature_distance(end, remote_end))))
    delta = magnetic_change(start, end)
    temporal = (waypoint.feature_distance(delta, magnetic_change(near_start, near_end)),
                waypoint.feature_distance(delta, magnetic_change(remote_start, remote_end)))
    return {
        method: {"near_ut": near, "remote_ut": remote, "advantage_ut": remote - near,
                 "win_credit": 1 if near < remote else .5 if near == remote else 0}
        for method, (near, remote) in zip(METHODS, (absolute, temporal), strict=True)
    }


def aggregate(scored, method):
    queries = defaultdict(list)
    for pair, measures in scored:
        queries[pair.query].append(measures[method])
    sessions = defaultdict(list)
    for edge, rows in queries.items():
        sessions[edge.start.session].append((median(row["advantage_ut"] for row in rows),
                                             mean(row["win_credit"] for row in rows), len(rows)))
    per_session = [{
        "session": session, "fold": waypoint.fold(session), "queries": len(rows), "pairs": sum(n for _, _, n in rows),
        "median_advantage_ut": median(delta for delta, _, _ in rows), "mean_win_share": mean(win for _, win, _ in rows),
    } for session, rows in sorted(sessions.items())]
    deltas = [row["median_advantage_ut"] for row in per_session]
    wins = [row["mean_win_share"] for row in per_session]
    return {
        "median_session_advantage_ut": median(deltas) if deltas else None,
        "mean_session_win_share": mean(wins) if wins else None,
        "session_advantage_distribution_ut": waypoint.distribution(deltas),
        "session_win_share_distribution": waypoint.distribution(wins),
        "session_advantage_counts": {"positive": sum(x > 0 for x in deltas), "negative": sum(x < 0 for x in deltas),
                                     "tied": sum(x == 0 for x in deltas)},
        "session_win_counts": {"above_half": sum(w > .5 for w in wins), "below_half": sum(w < .5 for w in wins),
                               "tied": sum(w == .5 for w in wins)},
        "pooled_descriptive": {
            key: waypoint.distribution(scores[method][key] for _, scores in scored)
            for key in ("near_ut", "remote_ut", "advantage_ut")
        } | {"win_share": mean(scores[method]["win_credit"] for _, scores in scored) if scored else None},
        "by_session": per_session,
    }


def geometry_summary(pairs):
    return {
        "near_reversed": sum(pair.near_reversed for pair in pairs), "remote_reversed": sum(pair.remote_reversed for pair in pairs),
        **{f"{role}_length_cm": waypoint.distribution(getattr(pair, role).length for pair in pairs)
           for role in ("query", "near", "remote")},
        **{f"{role}_bearing_difference_deg": waypoint.distribution(angle(pair.query, getattr(pair, role)) for pair in pairs)
           for role in ("near", "remote")},
        "near_max_endpoint_separation_cm": waypoint.distribution(
            max(math.dist(p.query.start.position, p.near.start.position), math.dist(p.query.end.position, p.near.end.position))
            for p in pairs),
        "remote_midpoint_separation_cm": waypoint.distribution(math.dist(p.query.midpoint, p.remote.midpoint) for p in pairs),
        "remote_length_ratio": waypoint.distribution(p.remote.length / p.query.length for p in pairs),
    }


def evaluate(pairs, features):
    scored = []
    excluded = Counter()
    roles = {role: Counter() for role in ROLES}
    ages = {role: [] for role in ROLES}
    for pair in pairs:
        labels = [p for e in (pair.query, pair.near, pair.remote) for p in (e.start, e.end)]
        samples = [features[p.feature_key] for p in labels]
        missing = []
        for role, sample in zip(ROLES, samples, strict=True):
            status = sample["status"]
            roles[role][status] += 1
            if status != "available":
                missing.append(f"{role}:{status}")
        if missing:
            excluded["|".join(missing)] += 1
            continue
        for role, sample in zip(ROLES, samples, strict=True):
            ages[role].append(sample["timestampMs"] - sample["sampleMs"])
        scored.append((pair, compare_edges(samples)))
    queries = {pair.query for pair, _ in scored}
    query_sessions = {edge.start.session for edge in queries}
    donor_sessions = {pair.near.start.session for pair, _ in scored}
    methods = {method: aggregate(scored, method) for method in METHODS}
    credits = {0: "remote", .5: "tied", 1: "near"}
    flips = Counter(f"{credits[scores['absolute']['win_credit']]}->{credits[scores['temporal']['win_credit']]}"
                    for _, scores in scored)
    abs_wins = methods["absolute"]["mean_session_win_share"]
    temporal_wins = methods["temporal"]["mean_session_win_share"]
    return {
        "analysis_scope": "matched_comparison" if min(len(query_sessions), len(donor_sessions)) >= 10 else "feasibility_only",
        "scored_pairs": len(scored), "scored_query_edges": len(queries), "scored_query_sessions": len(query_sessions),
        "scored_donor_sessions": len(donor_sessions), "query_donor_session_overlap": len(query_sessions & donor_sessions),
        "excluded_pairs": sum(excluded.values()), "excluded_by_feature_status": dict(excluded),
        "geometry_queries_without_scored_pairs": len({p.query for p in pairs} - queries),
        "geometry_query_sessions_without_scored_pairs": len({p.query.start.session for p in pairs} - query_sessions),
        "feature_statuses_by_role": {role: dict(counts) for role, counts in roles.items()},
        "complete_pair_age_ms_by_role": {role: waypoint.distribution(values) for role, values in ages.items()},
        "complete_pair_geometry": geometry_summary([pair for pair, _ in scored]),
        "methods": methods, "paired_win_transitions": dict(sorted(flips.items())),
        "equal_session_win_share_change": temporal_wins - abs_wins if scored else None,
    }, scored


def unpack_features(data, sessions):
    if waypoint.sha256(data) != FEATURE_ARTIFACT_SHA256:
        raise ValueError("wrong round-5 raw feature artifact")
    raw = json.loads(data)["features"]
    samples = {(row["id"], entry["timestampMs"]): entry for row in raw for entry in row["observations"]}
    expected = {p.feature_key for points in sessions.values() for p in points}
    if set(samples) != expected or len(samples) != sum(len(row["observations"]) for row in raw):
        raise ValueError("round-5 feature timestamps differ from the geometry input")
    return samples


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", type=Path, required=True)
    parser.add_argument("--features", type=Path, help="frozen round-5 raw JSON")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--raw-out", type=Path, help="optional public edge plan and complete pair evaluations")
    parser.add_argument("--geometry-only", action="store_true", help="freeze geometry without opening magnetic features")
    args = parser.parse_args(argv)
    if not args.geometry_only and not args.features:
        parser.error("--features is required to score the frozen pairs")
    base = (args.work / "public" / "ilc-imu").resolve()
    manifest_data = (base / "manifest.json").read_bytes()
    manifest = json.loads(manifest_data)
    builds = replay.members(manifest, "build")
    if manifest.get("drift") != "imu" or set(builds) & set(replay.members(manifest, "test")):
        parser.error("use the prepared public ILC real IMU build split")
    sessions = {name: waypoint.read_waypoints(base / "build" / name) for name in builds}
    pairs, geometry = freeze_plan(sessions)
    mismatches = {k: (v, geometry[k]) for k, v in EXPECTED.items() if geometry[k] != v}
    if mismatches:
        parser.error(f"public build-only geometry differs from the frozen design: {mismatches}")
    plan = json.dumps([asdict(pair) for pair in pairs], sort_keys=True, allow_nan=False)
    report = {"cohort": "public/ilc-imu/build", "manifest_sha256": waypoint.sha256(manifest_data),
              "geometry_plan_sha256": waypoint.sha256(plan.encode()), "geometry": geometry,
              "matched_pair_geometry": geometry_summary(pairs)}
    if not args.geometry_only:
        data = args.features.read_bytes()
        scores, complete = evaluate(pairs, unpack_features(data, sessions))
        report.update(feature_artifact_sha256=waypoint.sha256(data), results=scores)
        if args.raw_out:
            args.raw_out.write_text(json.dumps({"geometry_plan": json.loads(plan),
                                                "complete_pairs": [{"pair": asdict(p), "scores": s} for p, s in complete]},
                                               allow_nan=False), encoding="utf-8")
    args.out.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
