"""Audit bounded magnetic retrieval against exhaustive scoring on frozen public ILC prefixes."""

import argparse
from bisect import bisect_left, bisect_right
import hashlib
import hmac
import json
import math
from pathlib import Path
from tempfile import TemporaryDirectory

import cold_start_replay as replay


WINDOWS = ("route-04bb5a638579-1", "route-183033a61975-1", "route-1ccdea529c9e-1")
RADII_CM = (100, 300)


def point(cell):
    return (cell["x"], cell["y"])


def waypoint_bracket(path, timestamp):
    if not path.is_file():
        return None
    times = set()
    with path.open(encoding="utf-8") as stream:
        for line in stream:
            fields = line.split("\t", 2)
            if len(fields) == 3 and fields[1] == "TYPE_WAYPOINT":
                times.add(int(fields[0]))
    times = sorted(times)
    left, right = bisect_right(times, timestamp) - 1, bisect_left(times, timestamp)
    if left < 0 or right >= len(times):
        return None
    return {"previous_age_ms": timestamp - times[left], "next_age_ms": times[right] - timestamp,
            "gap_ms": times[right] - times[left]}


def score_arm(arm, truth):
    tested = dict(zip(map(point, arm["endpoints"]), arm["errorsUT"], strict=True))
    ranked = sorted(((p, score) for p, score in tested.items() if score is not None), key=lambda item: item[1])
    top = list(map(point, arm["topFive"]))
    scores = [score for _, score in ranked]
    best = ranked[0] if ranked else None
    remote = next((score for p, score in ranked if math.dist(p, best[0]) >= 300), None) if best else None
    summary = {"status": arm["status"], "method": arm["method"], "poses": arm["poses"],
               "elapsed_ms": arm.get("elapsedMs"), "tested_endpoints": len(tested), "feasible_endpoints": len(ranked),
               "best_error_ut": best[1] if best else None,
               "remote_score_gap_ut": remote - best[1] if remote is not None else None,
               "top_distances_cm": [math.dist(p, truth) for p in top], "radii": {}}
    best_near = {}
    for radius in RADII_CM:
        nearest = next(((i, p, score) for i, (p, score) in enumerate(ranked) if math.dist(p, truth) <= radius), None)
        best_near[radius] = nearest[1] if nearest else None
        summary["radii"][str(radius)] = {
            "tested": sum(math.dist(p, truth) <= radius for p in tested),
            "best_feasible": None if nearest is None else {
                "rank": nearest[0] + 1,
                "rank_interval": [bisect_left(scores, nearest[2]) + 1, bisect_right(scores, nearest[2])],
                "error_ut": nearest[2], "distance_cm": math.dist(nearest[1], truth),
            },
            **{f"top{k}": any(math.dist(p, truth) <= radius for p in top[:k]) for k in (1, 3, 5)},
        }
    return summary, best_near, tested, top


def score_query(audit, truth, supported):
    exact, best_near, _, exact_top = score_arm(audit["exhaustive"], truth)
    bounded, _, tested, bounded_top = score_arm(audit["bounded"], truth)
    for radius, coordinate in best_near.items():
        region = bounded["radii"][str(radius)]
        region["tested_exact_best"] = coordinate in tested if coordinate is not None else None
        region["exact_best_error_ut_if_tested"] = tested.get(coordinate)
    return {
        "imu_distance_cm": audit["distanceCm"], "observations": audit["observations"], "map_support_at_truth": supported,
        "mapped_endpoints": len(audit["mappedEndpoints"]),
        "nearest_mapped_endpoint_cm": min((math.dist(point(p), truth) for p in audit["mappedEndpoints"]), default=None),
        "top5_overlap_within100cm": sum(any(math.dist(p, q) <= 100 for q in bounded_top) for p in exact_top),
        "bounded": bounded, "exhaustive": exact,
    }


def public_alias(cohort, source_id):
    return "route-" + hmac.new(b"cold-replay-v1", f"{cohort.label}/{source_id}".encode(), hashlib.sha256).hexdigest()[:12]


def frozen_trials(args, cohort, temp):
    sessions, _ = replay.session_references(args, cohort, temp)
    map_data = replay.map_root(cohort.map_path)
    bounds = (float(map_data["width"]), float(map_data["height"]))
    # Freeze the public route aliases independently of any environment-specific private salt.
    aliases = {session.directory.name: public_alias(cohort, session.directory.name) for session in sessions}
    return {
        trial_name: replay.Trial(trial_name, session, reference, mode, start, end)
        for session in sessions
        for index, (reference, mode, start, end) in enumerate(replay.choose_trials(session, 2, bounds), 1)
        if mode == "cold" and (trial_name := f"{aliases[session.directory.name]}-{index}") in WINDOWS
    }


def capture(args, cohort, trials, temp, *, lossless_field=False, legacy_ilc_rooms=True, minimum_distance_cm=0):
    audit_path, field_path = temp / "audit.json", temp / "field.json"
    directories = []
    for name, trial in sorted(trials.items()):
        path = temp / name
        replay.write_trial(trial, path)
        directories.append(path)
    distance_flags = ["--sequence-audit-min-cm", str(minimum_distance_cm)] if minimum_distance_cm else []
    replay.evaluator(args, [
        "--map", str(cohort.map_path), "--build", ",".join(map(str, cohort.build)),
        "--test", ",".join(map(str, directories)), "--map-build", "fusion",
        "--blind-track", "--cold-sequence", "0", "--runs", "1",
        "--sequence-audit-out", str(audit_path),
        "--sequence-audit-field-out" if lossless_field else "--field-out", str(field_path),
        *replay.BASIC_FLAGS, *replay.geometry_flags(cohort, legacy_ilc_rooms=legacy_ilc_rooms), *distance_flags,
    ])
    data = audit_path.read_bytes()
    entries = {entry["session"]: entry for entry in json.loads(data)}
    if entries.keys() != trials.keys():
        raise ValueError("unexpected audit window set")
    return entries, data, field_path


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", type=Path, required=True)
    parser.add_argument("--eval", type=Path, required=True)
    parser.add_argument("--ilc-source", type=Path, required=True, help="source ILC floor containing path_data_files")
    parser.add_argument("--out", type=Path, required=True, help="aggregate comparison JSON")
    parser.add_argument("--raw-out", type=Path, help="optional per-endpoint evaluator JSON for the public sample")
    args = parser.parse_args(argv)
    args.eval = args.eval.resolve()
    args.sealed_office_sessions = None
    args.eval_timeout_s = 600
    cohort = next(replay.discover(args))
    if cohort.unavailable:
        parser.error(cohort.unavailable)
    with TemporaryDirectory(prefix="hpass-public-sequence-audit-") as directory:
        temp = Path(directory)
        trials = frozen_trials(args, cohort, temp)
        entries = {}
        if trials:
            entries, data, field_path = capture(args, cohort, trials, temp)
            if args.raw_out:
                args.raw_out.write_bytes(data)
            supported = replay.coverage_sampler(field_path)
        results = []
        for name in WINDOWS:
            if name not in trials:
                results.append({"window": name, "status": "missing_reference_or_cold_window"})
                continue
            entry, trial = entries[name], trials[name]
            if "audit" not in entry:
                results.append({"window": name, "status": "no_ready_sequence"})
                continue
            timestamp = entry["observationMs"] - trial.offset
            reference = trial.reference.at(timestamp)
            row = {"window": name, "observation_offset_ms": timestamp - trial.start_ms,
                   "magnetic_sample_age_ms": entry["observationMs"] - entry["magneticSampleMs"]
                   if entry.get("magneticSampleMs") is not None else None,
                   "waypoint_bracket": waypoint_bracket(args.ilc_source / "path_data_files" /
                                                         f"{trial.session.directory.name}.txt", timestamp)}
            if reference is None:
                results.append({**row, "status": "missing_reference_at_observation"})
                continue
            truth, distance_cm = reference
            results.append({**row, "status": "scored", "reference_distance_cm": distance_cm - trial.reference.at(trial.start_ms)[1],
                            **score_query(entry["audit"], truth, supported(truth))})
        report = {"cohort": cohort.label, "reference_source": cohort.source, "build_sessions": len(cohort.build),
                  "seed": 1, "planned_sessions": len(WINDOWS), "scored_sessions": sum(r["status"] == "scored" for r in results),
                  "evaluator_sha256": hashlib.sha256(args.eval.read_bytes()).hexdigest() if trials else None,
                  "manifest_sha256": hashlib.sha256(cohort.map_path.with_name("manifest.json").read_bytes()).hexdigest(),
                  "queries": results}
    args.out.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    return int(report["scored_sessions"] != len(WINDOWS))


if __name__ == "__main__":
    raise SystemExit(main())
