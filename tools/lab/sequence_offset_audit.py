"""Frozen offset-prior vs centered exact sequence ranking on new starts in public ILC."""

import argparse
from collections import Counter, defaultdict
from dataclasses import replace
import json
from pathlib import Path
import math
from statistics import median
from tempfile import TemporaryDirectory

import cold_start_replay as replay
import magnetic_edge_repeatability as archive
import magnetic_waypoint_repeatability as waypoint
import sequence_geometry_audit as geometry
import sequence_retrieval_audit as retrieval


MINIMUM_IMU_DISTANCE_CM = 900
EXPECTED_START_METERS = (52, 14, 40, 22, 16, 18, 26, 36, 38, 42, 14, 12, 24, 44, 30)
CHANNELS = ("vertical", "horizontal")
MAD_TO_SCALE = .67448975
MODES = ("centered", "shrinkage")


def select_new_starts(args, cohort, temp):
    stage_sessions, _ = replay.session_references(args, cohort, temp)
    available = {s.directory: s for s in stage_sessions}
    obj = replay.map_root(cohort.map_path)
    bounds = (float(obj["width"]), float(obj["height"]))
    trials, plan = {}, []
    for directory in sorted(cohort.tests, key=lambda d: retrieval.public_alias(cohort, d.name)):
        name = retrieval.public_alias(cohort, directory.name) + "-offset"
        session = available.get(directory)
        if session is None:
            plan.append({"window": name, "status": "reference_missing"})
            continue
        legacy = {start for _, mode, start, _ in replay.choose_trials(session, 2, bounds) if mode == "cold"}
        eligible = [(ref, start, end) for ref, mode, start, end in replay.choose_trials(session, 0, bounds)
                    if mode == "cold" and start not in legacy and ref.at(end)[1] - ref.at(start)[1] >= 2000]
        if not eligible:
            plan.append({"window": name, "status": "no_eligible_new_start"})
            continue
        eligible.sort(key=lambda row: row[1])
        reference, start, end = eligible[len(eligible) // 2]
        session = replace(session, label=name.removesuffix("-offset"))
        trials[name] = replay.Trial(name, session, reference, "cold", start, end)
        plan.append({"window": name, "status": "selected", "start_ms": start, "end_ms": end,
                     "start_distance_cm": reference.at(start)[1], "eligible_new_starts": len(eligible),
                     "excluded_pr_starts_ms": sorted(legacy)})
    return trials, plan


def near_opportunities(sessions):
    groups = {name: waypoint.fold(name) for name in sessions}
    selected = []
    for session, points in sessions.items():
        for query in points:
            for donor, references in sessions.items():
                if groups[donor] == groups[session] or not references:
                    continue
                distance, point = min(((math.dist(query.position, p.position), p) for p in references),
                                      key=lambda item: (item[0], item[1].timestamp_ms, item[1].ordinal))
                if distance <= 100:
                    selected.append((query, point))
    return selected


def estimate_prior(opportunities, features):
    by_query = defaultdict(list)
    contributors = set()
    used_pairs = 0
    for query, donor in opportunities:
        left, right = features[query.feature_key], features[donor.feature_key]
        if left["status"] != "available" or right["status"] != "available":
            continue
        by_query[query].append({c: abs(left[c] - right[c]) for c in CHANNELS})
        contributors.add(donor.session)
        used_pairs += 1
    by_session = defaultdict(list)
    for query, matches in by_query.items():
        by_session[query.session].append({c: median(m[c] for m in matches) for c in CHANNELS})
    session_medians = [{c: median(q[c] for q in queries) for c in CHANNELS} for queries in by_session.values()]
    if not session_medians:
        raise ValueError("no fresh matched training observations for prior")
    abs_medians = {c: median(s[c] for s in session_medians) for c in CHANNELS}
    return {"opportunities": len(opportunities), "used_pairs": used_pairs, "queries": len(by_query),
            "query_sessions": len(by_session), "donor_sessions": len(contributors),
            "query_donor_session_overlap": len(set(by_session) & contributors),
            "median_absolute_difference_ut": abs_medians,
            "tau_ut": {c: max(1., abs_medians[c] / MAD_TO_SCALE) for c in CHANNELS}}


def capture_requests(plan, trials, captures):
    selected = []
    for row in plan:
        name = row["window"]
        if name not in trials:
            continue
        entry = captures[name]
        if "audit" not in entry:
            continue
        audit = entry["audit"]
        samples = audit["samples"]
        if (len(samples) != audit["observations"] or not samples
            or audit["distanceCm"] < MINIMUM_IMU_DISTANCE_CM
            or samples[-1]["motionMs"] != entry["observationMs"]
            or samples[-1]["magneticMs"] != entry["magneticSampleMs"]
            or any(not 0 <= sample["motionMs"] - sample["magneticMs"] <= 250 for sample in samples)):
            raise ValueError(f"{name}: inconsistent captured prefix")
        selected.append({"id": name, "samples": samples})
    return selected


def evaluate_query(plan_row, trial, capture, result, supported):
    if trial is None:
        return plan_row
    if capture is None or "audit" not in capture:
        return {**plan_row, "status": "no_ready_prefix"}
    audit = capture["audit"]
    timestamp = capture["observationMs"] - trial.offset
    reference = trial.reference.at(timestamp)
    row = {**plan_row, "observation_offset_ms": timestamp - trial.start_ms,
           "magnetic_age_ms": capture["observationMs"] - capture["magneticSampleMs"],
           "imu_distance_cm": audit["distanceCm"], "observations": audit["observations"],
           "variation_ut": result["variationUT"], "mapped_endpoints": len(audit["mappedEndpoints"]),
           "feasible_poses": result["feasiblePoses"]}
    if result["passesVariationGate"] != (audit["exhaustive"]["poses"] > 0):
        raise ValueError(f"{trial.name}: reranking changed the signal gate")
    if reference is None:
        return {**row, "status": "observation_reference_missing"}
    truth, distance = reference
    row.update(map_support_at_truth=supported(truth),
               nearest_mapped_endpoint_cm=min((math.dist(retrieval.point(p), truth) for p in audit["mappedEndpoints"]), default=None),
               reference_distance_cm=distance - trial.reference.at(trial.start_ms)[1])
    if not result["passesVariationGate"]:
        return {**row, "status": "variation_blocked"}
    centered, shrinkage = (result[mode] for mode in MODES)
    if (centered["endpoints"] != audit["mappedEndpoints"] or shrinkage["endpoints"] != centered["endpoints"]
        or shrinkage["poses"] != centered["poses"]
        or any((a is None) != (b is None) for a, b in zip(centered["errorsUT"], shrinkage["errorsUT"], strict=True))):
        raise ValueError(f"{trial.name}: differing candidate geometry or feasibility")
    row["centered_max_reproduction_delta_ut"] = geometry.verify_pdr_scores(centered, audit["exhaustive"])
    if not result["feasiblePoses"]:
        return {**row, "status": "no_feasible_poses"}
    for mode in MODES:
        arm = retrieval.score_arm(result[mode], truth)[0]
        arm["legacy_fit_status"] = arm.pop("status")
        row[mode] = arm
    return {**row, "status": "scored"}


def hit(row, mode, radius, k):
    return row.get(mode, {}).get("radii", {}).get(str(radius), {}).get(f"top{k}", False)


def summarize(rows):
    counts = {mode: {str(radius): {f"top{k}": sum(hit(row, mode, radius, k) for row in rows) for k in (1, 3, 5)}
                     for radius in retrieval.RADII_CM} for mode in MODES}
    changes = {}
    for radius in retrieval.RADII_CM:
        outcomes = [(hit(row, "centered", radius, 5), hit(row, "shrinkage", radius, 5)) for row in rows]
        changes[str(radius)] = {"gains": outcomes.count((False, True)), "losses": outcomes.count((True, False)),
                                "both_hit": outcomes.count((True, True))}
    one, three = changes["100"], changes["300"]
    retain = one["gains"] - one["losses"] >= 2 and three["gains"] >= three["losses"]
    return {"planned": len(rows), "query_sessions": len(rows), "statuses": dict(Counter(row["status"] for row in rows)),
            "hits": counts, "top5_paired_changes": changes, "retention": "diagnostic_only" if retain else "reject_frozen_prior"}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", type=Path, required=True)
    parser.add_argument("--eval", type=Path)
    parser.add_argument("--features", type=Path, help="frozen round-5 raw public build JSON")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--raw-out", type=Path, help="public frozen prefixes and both exact score arrays")
    stages = parser.add_mutually_exclusive_group()
    stages.add_argument("--geometry-only", action="store_true")
    stages.add_argument("--prior-only", action="store_true", help="fit from the build archive without test sensor replay")
    args = parser.parse_args(argv)
    if not args.geometry_only and args.features is None:
        parser.error("--features is required for the build prior")
    if not args.geometry_only and not args.prior_only and args.eval is None:
        parser.error("--eval is required for replay")
    args.eval_timeout_s = 600
    args.sealed_office_sessions = None
    cohort = next(replay.discover(args))
    if cohort.unavailable or len(cohort.build) != 101 or len(cohort.tests) != 15:
        parser.error("use the frozen prepared public ILC build/test split")
    with TemporaryDirectory(prefix="hpass-sequence-offset-prior-") as directory:
        temp = Path(directory)
        trials, plan = select_new_starts(args, cohort, temp)
        if len(trials) == 15 and tuple(round(row["start_distance_cm"] / 100) for row in plan) != EXPECTED_START_METERS:
            parser.error("new start geometry differs from the frozen design")
        builds = {p.name: waypoint.read_waypoints(p) for p in cohort.build}
        opportunities = near_opportunities(builds)
        if len(opportunities) != 1071:
            parser.error("training pair geometry differs from the frozen design")
        report = {"cohort": cohort.label, "build_sessions": len(cohort.build), "query_sessions": len(cohort.tests),
                  "seed": 1, "start_plan": plan, "minimum_imu_distance_cm": MINIMUM_IMU_DISTANCE_CM,
                  "start_plan_sha256": waypoint.sha256(json.dumps(plan, sort_keys=True).encode()),
                  "manifest_sha256": waypoint.sha256(cohort.map_path.with_name("manifest.json").read_bytes())}
        if not args.geometry_only:
            archive_data = args.features.read_bytes()
            report["build_feature_artifact_sha256"] = waypoint.sha256(archive_data)
            report["prior"] = estimate_prior(opportunities, archive.unpack_features(archive_data, builds))
        if not args.geometry_only and not args.prior_only:
            args.eval = args.eval.resolve()
            captures, results = {}, {}
            supported = None
            if trials:
                captures, captured_data, field_path = retrieval.capture(
                    args, cohort, trials, temp, lossless_field=True, legacy_ilc_rooms=False,
                    minimum_distance_cm=MINIMUM_IMU_DISTANCE_CM,
                )
                report["blind_capture_sha256"] = waypoint.sha256(captured_data)
                report["field_sha256"] = waypoint.sha256(field_path.read_bytes())
                supported = replay.coverage_sampler(field_path)
                windows = capture_requests(plan, trials, captures)
                if windows:
                    tau = report["prior"]["tau_ut"]
                    request_path, result_path, map_path = [temp / name for name in ("offset-request.json", "offset-result.json",
                                                                                  "mapped-field.json")]
                    request = {"tauVerticalUT": tau["vertical"], "tauHorizontalUT": tau["horizontal"], "windows": windows}
                    request_path.write_text(json.dumps(request, allow_nan=False), encoding="utf-8")
                    map_data = replay.map_root(cohort.map_path)
                    map_data["magField"] = replay.read_json(field_path)
                    map_path.write_text(json.dumps(map_data, allow_nan=False), encoding="utf-8")
                    replay.evaluator(args, ["--map", str(map_path), "--sequence-offset-audit-in", str(request_path),
                                            "--sequence-offset-audit-out", str(result_path)])
                    results = {row["id"]: row for row in replay.read_json(result_path)}
                    if results.keys() != {w["id"] for w in windows}:
                        raise ValueError("unexpected exact scoring window set")
            rows = [evaluate_query(row, trials.get(row["window"]), captures.get(row["window"]),
                                   results.get(row["window"]), supported) for row in plan]
            report.update(results=summarize(rows), queries=rows, evaluator_sha256=waypoint.sha256(args.eval.read_bytes()))
            if args.raw_out:
                args.raw_out.write_text(json.dumps({"capture": captures, "exact_scores": results}, allow_nan=False), encoding="utf-8")
    args.out.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
