#!/usr/bin/env python3
"""Paired production survey replay using the existing prepared private Lab inputs."""

import argparse
from collections import Counter
import json
import math
import os
from pathlib import Path
import re
import statistics
import subprocess
import tempfile


FRAME = "map-xy-up-v1"
GRADES = ("green", "yellow", "red", "gray")
VECTOR_STATUSES = ("unavailable", "inconclusive", "agreement", "disagreement")
BIAS_REASONS = (
    "accepted", "insufficientObservations", "poorConditioning", "insufficientHoldout",
    "unstableFit", "implausibleField", "heldOutResidual", "heldOutRegression",
)
MODES = ("existing", "same_place_bias")


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def numbers(values):
    return [value for value in values if type(value) in (int, float) and math.isfinite(value)]


def percentile(values, fraction):
    return round(values[int((len(values) - 1) * fraction + 0.5)], 4) if values else None


def distribution(values):
    values = sorted(numbers(values))
    return {
        "n": len(values),
        "p50": round(statistics.median(values), 4) if values else None,
        "p90": percentile(values, 0.9),
    }


def label(value, allowed):
    return value if value in allowed else "unknown"


def vector_status(verdict):
    return label((verdict.get("vectorCheck") or {}).get("status", "unavailable"), VECTOR_STATUSES)


def segment_summary(export):
    rows = [segment for segment in export["segments"] if not segment["deleted"]]
    has_frame = export.get("vectorFrame") == FRAME
    axes = [row for segment in rows for row in segment["raw"]]
    vectors = [segment["verdict"].get("vectorCheck") or {} for segment in rows]
    scalar_vector = Counter(
        (label(segment["verdict"]["grade"], GRADES), vector_status(segment["verdict"]))
        for segment in rows
    )
    return {
        "routes": len({segment["session"] for segment in rows}),
        "quality_rejected_routes": sum(not session["kept"] for session in export.get("sessions", [])),
        "segments": len(rows),
        "excluded_deleted_segments": len(export["segments"]) - len(rows),
        "rows": len(axes),
        "map_axis_rows": sum(len(row) == 7 and len(numbers(row[4:])) == 3 for row in axes) if has_frame else 0,
        "vector_frame": FRAME if has_frame else None,
        "scalar_grade_by_vector_status": {
            grade: {status: scalar_vector[grade, status] for status in (*VECTOR_STATUSES, "unknown")}
            for grade in (*GRADES, "unknown")
        },
        "scalar_conflict_segments": sum(bool(segment["verdict"].get("conflicts")) for segment in rows),
        "scalar_overlap_m": distribution(segment["verdict"].get("overlapM") for segment in rows),
        "vector_coverage_share": distribution(vector.get("coverage") for vector in vectors),
        "vector_matched_cells": distribution(vector.get("matchedCells") for vector in vectors),
        "vector_overlap_m": distribution(vector.get("overlapM") for vector in vectors),
        "vector_residual_ut": distribution(vector.get("residualUT") for vector in vectors),
        "axis_residual_ut": {
            axis: distribution(residual[index] for vector in vectors
                               if len(residual := (vector.get("perAxisResidualUT") or [])) == 3)
            for index, axis in enumerate(("map_x", "map_y", "up"))
        },
        "distance_since_survey_anchor_m": distribution(segment.get("driftM") for segment in rows),
    }


def compare_segments(before, after):
    old, new = ({segment["id"]: segment["verdict"] for segment in export["segments"] if not segment["deleted"]}
                for export in (before, after))
    common = old.keys() & new.keys()
    return {
        "shared_segments": len(common),
        "existing_only": len(old.keys() - new.keys()),
        "candidate_only": len(new.keys() - old.keys()),
        "scalar_grade_changed": sum(old[key]["grade"] != new[key]["grade"] for key in common),
        "vector_status_changed": sum(vector_status(old[key]) != vector_status(new[key]) for key in common),
    }


def bias_summary(report):
    bias = report.get("samePlaceBias")
    if bias is None:
        return {"status": "diagnostics_unavailable"}
    groups = bias["groups"]
    counts = Counter(label(group["reason"], BIAS_REASONS) for group in groups)
    safe_group_keys = {
        "sessions": "sessions", "candidatePairs": "candidate_pairs", "supportPlaces": "support_places",
        "withinSessionPairs": "within_session_pairs", "crossSessionPairs": "cross_session_pairs",
        "heldOutPlaces": "held_out_places", "heldOutCrossSessionPlaces": "held_out_cross_session_places",
        "conditionRatio": "condition_ratio", "baselineMedianUT": "existing_median_ut",
        "correctedMedianUT": "corrected_median_ut", "correctedP90UT": "corrected_p90_ut",
    }
    diagnostics = []
    for group in groups:
        safe_group = {"reason": label(group["reason"], BIAS_REASONS)}
        for source, target in safe_group_keys.items():
            value = numbers([group.get(source)])
            if value:
                safe_group[target] = round(value[0], 4)
        diagnostics.append(safe_group)
    diagnostics.sort(key=lambda group: json.dumps(group, sort_keys=True))
    status = "applied" if bias["appliedSessions"] else "not_applied" if bias["attemptedSessions"] else "not_attempted"
    return {
        "status": status,
        "attempted_sessions": int(bias["attemptedSessions"]),
        "applied_sessions": int(bias["appliedSessions"]),
        "group_reasons": dict(counts),
        "held_out_diagnostics": diagnostics,
    }


def localization_metrics(reports):
    errors = numbers(error for report in reports for error in report["errorsCm"])
    reference = sum(report["refPoints"] for report in reports)
    return {
        "ref_points": reference,
        "fixes": len(errors),
        "fix_share": round(len(errors) / reference, 4) if reference else None,
        "wrong_fixes_over_5m": sum(error > 500 for error in errors),
        "error_m": distribution(error / 100 for error in errors),
        "reference_in_map_share": distribution(report.get("inMapShare") for report in reports),
    }


def paired_localization(before, after):
    # hpass-eval preserves the test session order and appends seeds in ascending order.
    if not before or [report["session"] for report in before] != [report["session"] for report in after]:
        return {"status": "unavailable", "reason": "unpaired_replay_reports"}
    return {"status": "completed", "paired_runs": len(before),
            **{mode: localization_metrics(reports) for mode, reports in zip(MODES, (before, after))}}


def member_names(site, key):
    names = (entry["name"] for entry in site.get(key, []) if isinstance(entry, dict)) if key == "office" else site.get(key, [])
    return sorted({name for name in names if isinstance(name, str) and name not in ("", ".", "..")
                   and all(character not in name for character in ("/", "\\", ","))})


def has_numeric_samples(path, axes, minimum=1):
    if not path.is_file():
        return False
    timestamps = set()
    with path.open(encoding="utf-8-sig") as stream:
        next(stream, None)
        for line in stream:
            fields = line.split(",", axes + 1)
            if len(fields) < axes + 1:
                continue
            try:
                timestamp = int(fields[0])
                values = [float(value) for value in fields[1:axes + 1]]
            except ValueError:
                continue
            if all(math.isfinite(value) for value in values):
                timestamps.add(timestamp)
                if len(timestamps) >= minimum:
                    return True
    return False


def has_device_identity(build):
    path = build / "meta.json"
    identity = read_json(path).get("mag_calibration_device") if path.is_file() else None
    return isinstance(identity, str) and bool(identity.strip())


def localization_folds(directory, site, builds):
    seen = {build.name for build in builds}
    tests, office = [], []
    for name in member_names(site, "office"):
        path = directory / "office" / name
        if name not in seen and has_numeric_samples(path / "truth.csv", 2, minimum=2):
            office.append(path)
            seen.add(name)
    for name in member_names(site, "test"):
        path = directory / "test" / name
        if name not in seen and (path / "imu.csv").is_file():
            tests.append(path)
    truth = [test for test in tests if has_numeric_samples(test / "truth.csv", 2, minimum=2)]
    survey = [test for test in tests if test not in truth]
    patterns = {"companion_truth": [(builds, office)] if office else [],
                "recorded_reference": [(builds, truth)] if truth else [],
                "survey_reference": [(builds, survey)] if survey else []}
    if not tests and not office and len(builds) >= 3:
        patterns["survey_reference"] = [([other for other in builds if other != held], [held]) for held in builds]
    return patterns


def run_command(command, bias_on):
    env = dict(os.environ, HPASS_SAME_PLACE_BIAS="1" if bias_on else "0", SWIFT_DETERMINISTIC_HASHING="1")
    try:
        # The tools' own output can contain route names and coordinates.
        return subprocess.run(command, env=env, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=1200, check=False).returncode
    except subprocess.TimeoutExpired:
        return "timeout"
    except OSError:
        return "command_unavailable"


def execute_build(binary, map_path, builds, out, bias_on):
    report, segments = out / "report.json", out / "segments.json"
    result = run_command([binary, "--map", str(map_path), "--sessions", ",".join(map(str, builds)),
                          "--id", "survey-qa", "--name", "Survey QA", "--out", str(out / "map.hpmp"),
                          "--report", str(report), "--segments-out", str(segments)], bias_on)
    if result == 3 and segments.is_file():
        return {"status": "all_build_sessions_rejected"}, read_json(segments)
    if result != 0 or not report.is_file() or not segments.is_file():
        return {"status": "build_failed", "exit": result}, None
    data = read_json(report)
    result = {"status": "completed", "map_cells": int(data["fieldCells"]),
              "geometry_coverage_share": next(iter(numbers([data.get("coverage")])), None)}
    if bias_on:
        result["calibration"] = bias_summary(data)
    return result, read_json(segments)


def replay_localization(binary, map_path, folds, out, runs):
    if not folds:
        return {"status": "unavailable", "reason": "no_eligible_holdout"}
    out.mkdir()
    reports = {mode: [] for mode in MODES}
    for index, (builds, tests) in enumerate(folds):
        pair = {}
        for mode in MODES:
            path = out / f"eval-{mode}-{index}.json"
            result = run_command([binary, "--map", str(map_path), "--build", ",".join(map(str, builds)),
                                  "--test", ",".join(map(str, tests)), "--json", str(path), "--runs", str(runs),
                                  "--map-build", "production", "--motion", "pdr-imu", "--carry-motion",
                                  "--rooms", "--stationary-freeze", "--no-ble", "--oracle-start", "--start-heading",
                                  "unknown", "--no-tracking-calibration"], mode != MODES[0])
            if result != 0 or not path.is_file():
                return {"status": "unavailable", "reason": "holdout_run_failed", "exit": result,
                        "planned_folds": len(folds), "completed_folds": index}
            pair[mode] = read_json(path)
            # Each (session, seed) should yield one report, even if it has zero fixes.
            if Counter(report["session"] for report in pair[mode]) != Counter({test.name: runs for test in tests}):
                return {"status": "unavailable", "reason": "incomplete_holdout_reports",
                        "planned_folds": len(folds), "completed_folds": index}
        for mode in MODES:
            reports[mode] += pair[mode]
    return {"folds": len(folds), **paired_localization(*(reports[mode] for mode in MODES))}


def replay_site(directory, site, builder, evaluator, runs):
    builds = [directory / "build" / name for name in member_names(site, "build")]
    builds = [build for build in builds if (build / "imu.csv").is_file()]
    map_path = directory / "map.json"
    if len(builds) < 2 or not map_path.is_file():
        return {"status": "unavailable", "reason": "insufficient_build_sessions_or_missing_map"}
    with_raw = [build for build in builds if has_numeric_samples(build / "mag_raw.csv", 3)]
    identities = sum(has_device_identity(build) for build in with_raw)
    out = {"status": "completed", "build_sessions": len(builds), "raw_magnetometer_sessions": len(with_raw),
           "raw_sessions_with_device_identity": identities, "raw_sessions_without_device_identity": len(with_raw) - identities}
    with tempfile.TemporaryDirectory(prefix="hpass-survey-qa-") as temporary:
        temporary = Path(temporary)
        exports = {}
        for mode in MODES:
            mode_dir = temporary / mode
            mode_dir.mkdir()
            out[mode], exports[mode] = execute_build(builder, map_path, builds, mode_dir, mode != MODES[0])
            if exports[mode] is not None:
                out[mode]["routes"] = segment_summary(exports[mode])
        if all(exports.values()):
            out["paired_routes"] = compare_segments(*(exports[mode] for mode in MODES))
        if all(out[mode]["status"] == "completed" for mode in MODES):
            out["localization"] = {name: replay_localization(evaluator, map_path, folds, temporary / name, runs)
                                   for name, folds in localization_folds(directory, site, builds).items()}
            if (out[MODES[1]]["calibration"]["status"] == "diagnostics_unavailable"
                    or any(result["status"] != "completed" and result.get("reason") != "no_eligible_holdout"
                           for result in out["localization"].values())):
                out["status"] = "incomplete_evidence"
        else:
            out["status"] = "incomplete_build_pair"
    return out


def replay(private, builder, evaluator, runs, selected_site=None):
    out = {"kind": "survey-qa-paired-replay", "version": 1, "runs_per_holdout": runs, "sites": [],
           "localization_protocol": "known-start-magnetometer-and-imu-unknown-heading"}
    revision = os.environ.get("GITHUB_SHA", "")
    if re.fullmatch(r"[0-9a-f]{40}", revision):
        out["commit"] = revision
    manifest = private / "manifest.json"
    if manifest.is_file():
        sites = sorted((site for site in read_json(manifest)
                        if re.fullmatch(r"site-[0-9a-f]{6}", site["label"])
                        and (selected_site is None or site["label"] == selected_site)), key=lambda site: site["label"])
        for site in sites:
            try:
                result = replay_site(private / site["label"], site, builder, evaluator, runs)
            except (OSError, ValueError, TypeError, KeyError):
                # Keep data and tooling errors distinct from absence without printing private paths or fields.
                result = {"status": "invalid_replay_inputs_or_reports"}
            out["sites"].append({"site": site["label"], **result})
    statuses = {site["status"] for site in out["sites"]}
    if statuses - {"completed", "unavailable"}:
        out["status"] = "incomplete"
    elif "completed" in statuses:
        out["status"] = "completed"
    else:
        out["status"] = "unavailable"
        out["reason"] = "no_eligible_prepared_sites" if statuses else "no_prepared_private_sites"
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--private", required=True, type=Path, help="Lab's prepared private directory")
    parser.add_argument("--build-exe", required=True, help="Path to hpass-build")
    parser.add_argument("--eval-exe", required=True, help="Path to hpass-eval")
    parser.add_argument("--site", help="One prepared opaque site label")
    parser.add_argument("--runs", type=int, default=1, help="Shared seeds per held-out session")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")
    try:
        result = replay(args.private, args.build_exe, args.eval_exe, args.runs, args.site)
    except (OSError, ValueError, TypeError, KeyError):
        result = {"kind": "survey-qa-paired-replay", "version": 1, "status": "invalid_private_manifest"}
    print(json.dumps(result, indent=2, sort_keys=True, allow_nan=False))
    return 1 if result["status"] in ("incomplete", "invalid_private_manifest") else 0


if __name__ == "__main__":
    raise SystemExit(main())
