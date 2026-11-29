"""Compare PDR and reference geometry with unchanged magnetic samples on three frozen ILC prefixes."""

import argparse
import hashlib
import json
import math
from pathlib import Path
from tempfile import TemporaryDirectory

import cold_start_replay as replay
import sequence_retrieval_audit as retrieval


REPRODUCTION_TOLERANCE_UT = 1e-10


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def shape(points):
    return {"length_cm": sum(math.dist(a, b) for a, b in zip(points, points[1:])),
            "displacement_cm": math.dist(points[0], points[-1])}


def fit_similarity(pdr, reference):
    p = [(x - pdr[-1][0], y - pdr[-1][1]) for x, y in pdr]
    q = [(x - reference[-1][0], y - reference[-1][1]) for x, y in reference]
    energy = sum(x*x + y*y for x, y in p)
    if energy == 0:
        raise ValueError("degenerate PDR geometry")
    dot = sum(x*u + y*v for (x, y), (u, v) in zip(p, q, strict=True))
    cross = sum(x*v - y*u for (x, y), (u, v) in zip(p, q, strict=True))
    c, s = dot / energy, cross / energy
    yaw_deg = math.degrees(math.atan2(s, c))
    fitted = [(reference[-1][0] + c*x - s*y, reference[-1][1] + s*x + c*y) for x, y in p]
    residuals = [math.dist(a, b) for a, b in zip(fitted, reference, strict=True)]
    return fitted, {"scale": math.hypot(c, s), "yaw_deg": yaw_deg,
                    "yaw_offset_from_15deg_grid_deg": (yaw_deg + 7.5) % 15 - 7.5,
                    "rms_cm": math.sqrt(sum(r*r for r in residuals) / len(residuals)), "max_cm": max(residuals)}


def reference_in_pdr_frame(reference, yaw_deg):
    # Match the angular-grid phase of the PDR arm. Preserve reference lengths.
    c, s = math.cos(math.radians(yaw_deg)), math.sin(math.radians(yaw_deg))
    end_x, end_y = reference[-1]
    return [(c * (x - end_x) + s * (y - end_y), -s * (x - end_x) + c * (y - end_y)) for x, y in reference]


def verify_snapshot(entry, baseline):
    for key in ("observationMs", "magneticSampleMs"):
        if entry.get(key) != baseline.get(key):
            raise ValueError(f"{entry['session']}: changed {key}")
    a, b = entry["audit"], baseline["audit"]
    for key in ("distanceCm", "observations", "mappedEndpoints"):
        if a[key] != b[key]:
            raise ValueError(f"{entry['session']}: changed {key}")
    for arm in ("bounded", "exhaustive"):
        if {k: v for k, v in a[arm].items() if k != "elapsedMs"} != {
            k: v for k, v in b[arm].items() if k != "elapsedMs"
        }:
            raise ValueError(f"{entry['session']}: changed baseline {arm} retrieval")
    samples = a["samples"]
    times = [row["motionMs"] for row in samples]
    if (len(samples) != a["observations"] or not samples
        or any(left >= right for left, right in zip(times, times[1:]))
        or any(not 0 <= row["motionMs"] - row["magneticMs"] <= 250 for row in samples)
        or samples[-1]["motionMs"] != entry["observationMs"]
        or samples[-1]["magneticMs"] != entry["magneticSampleMs"]):
        raise ValueError(f"{entry['session']}: incomplete or inconsistent magnetic timing")
    return samples


def prepare_window(name, trial, entry, baseline, source):
    samples = verify_snapshot(entry, baseline)
    reference = []
    sample_info = []
    waypoints = source / "path_data_files" / f"{trial.session.directory.name}.txt"
    for sample in samples:
        timestamp = sample["motionMs"] - trial.offset
        position = trial.reference.at(timestamp)
        if position is None:
            raise ValueError(f"{name}: missing reference at a sampled motion timestamp")
        reference.append(position[0])
        sample_info.append({
            "motion_offset_ms": timestamp - trial.start_ms,
            "magnetic_age_ms": sample["motionMs"] - sample["magneticMs"],
            "waypoint_bracket": retrieval.waypoint_bracket(waypoints, timestamp),
        })
    pdr = [retrieval.point(s["position"]) for s in samples]
    aligned, alignment = fit_similarity(pdr, reference)

    def encode(points):
        return [{"x": x, "y": y} for x, y in points]

    request = {"id": name, "samples": samples, "reference": encode(reference), "alignedPDR": encode(aligned),
               "referenceInPDRFrame": encode(reference_in_pdr_frame(reference, alignment["yaw_deg"]))}
    metrics = {"window": name, "observations": len(samples), "sample_timing": sample_info,
               "pdr_span_cm": samples[-1]["distanceCm"] - samples[0]["distanceCm"],
               "pdr_sample_shape": shape(pdr), "reference_sample_shape": shape(reference), "similarity_pdr_to_reference": alignment}
    return request, metrics


def verify_pdr_scores(result, baseline):
    if any(result[key] != baseline[key] for key in ("status", "poses", "endpoints", "topFive")):
        raise ValueError("changed PDR score metadata or displayed rank")
    pairs = list(zip(result["errorsUT"], baseline["errorsUT"], strict=True))
    if any((a is None) != (b is None) for a, b in pairs):
        raise ValueError("changed PDR score feasibility")
    finite = [i for i, (a, _) in enumerate(pairs) if a is not None]
    maximum = max((abs(pairs[i][0] - pairs[i][1]) for i in finite), default=0)
    if maximum > REPRODUCTION_TOLERANCE_UT:
        raise ValueError(f"changed PDR residuals beyond tolerance ({maximum} µT)")
    if sorted(finite, key=lambda i: pairs[i][0]) != sorted(finite, key=lambda i: pairs[i][1]):
        raise ValueError("changed complete PDR rank order")
    return maximum


def summarize(result, request, baseline, metrics, *, use_rooms):
    truth = retrieval.point(request["reference"][-1])
    baseline_exact = baseline["audit"]["exhaustive"]
    if result["passesVariationGate"] != (baseline_exact["poses"] > 0):
        raise ValueError(f"{result['id']}: changed variation gate")
    reproduction_delta = (verify_pdr_scores(result["pdr"], baseline_exact)
                          if use_rooms and result["passesVariationGate"] else None)
    endpoints = result["pdr"]["endpoints"]
    if any(result[arm]["endpoints"] != endpoints for arm in ("referenceShape", "referenceShapeMapFrame")):
        raise ValueError(f"{result['id']}: changed endpoint order or support")
    out = {**metrics, "feature_variation_ut": result["variationUT"],
           "mapped_endpoints": len(endpoints),
           "passes_production_variation_gate": result["passesVariationGate"],
           "pdr_max_reproduction_delta_ut": reproduction_delta,
           "score_scope": "matched_scoring" if result["passesVariationGate"] else "offline_counterfactual_only",
           "native_reference": result["nativeReference"], "aligned_pdr": result["alignedPDR"]}
    for key, name in (("pdr", "pdr_exact"), ("referenceShape", "reference_shape_exact"),
                      ("referenceShapeMapFrame", "reference_shape_map_frame_exact"),
                      ("translatedReference", "native_reference_translated")):
        arm = retrieval.score_arm(result[key], truth)[0]
        for region in arm["radii"].values():
            best = region["best_feasible"]
            region["local_to_global_gap_ut"] = (best["error_ut"] - arm["best_error_ut"]
                                                 if best is not None and key != "translatedReference" else None)
        out[name] = arm
    return out


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", type=Path, required=True)
    parser.add_argument("--eval", type=Path, required=True)
    parser.add_argument("--ilc-source", type=Path, required=True)
    parser.add_argument("--baseline-raw", type=Path, required=True, help="round-3 frozen retrieval audit raw JSON")
    parser.add_argument("--geometry", choices=("legacy-rooms", "union"), default="legacy-rooms")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--raw-out", type=Path, help="optional diagnostic-only samples, positions, and per-endpoint scores")
    args = parser.parse_args(argv)
    args.eval = args.eval.resolve()
    args.eval_timeout_s = 600
    args.sealed_office_sessions = None
    cohort = next(replay.discover(args))
    if cohort.unavailable:
        parser.error(cohort.unavailable)
    baseline_data = args.baseline_raw.read_bytes()
    baseline = {entry["session"]: entry for entry in json.loads(baseline_data)}
    if set(baseline) != set(retrieval.WINDOWS):
        parser.error("round-3 audit is missing frozen windows")
    with TemporaryDirectory(prefix="hpass-public-sequence-geometry-") as directory:
        temp = Path(directory)
        trials = retrieval.frozen_trials(args, cohort, temp)
        if set(trials) != set(retrieval.WINDOWS):
            parser.error("prepared inputs are missing frozen windows")
        entries, capture_data, field_path = retrieval.capture(args, cohort, trials, temp, lossless_field=True)
        windows, metrics = {}, {}
        for name in retrieval.WINDOWS:
            windows[name], metrics[name] = prepare_window(name, trials[name], entries[name], baseline[name], args.ilc_source)
        # Reference coordinates are prepared only after the blind evaluator has exited.
        request_path, result_path, map_path = temp / "geometry-request.json", temp / "geometry-result.json", temp / "mapped-field.json"
        request_path.write_text(json.dumps({"windows": list(windows.values())}, allow_nan=False), encoding="utf-8")
        mapped = replay.map_root(cohort.map_path)
        field_data = field_path.read_bytes()
        mapped["magField"] = json.loads(field_data)
        map_path.write_text(json.dumps(mapped, allow_nan=False), encoding="utf-8")
        use_rooms = args.geometry == "legacy-rooms"
        geometry_flags = ["--rooms"] if use_rooms else []
        replay.evaluator(args, ["--map", str(map_path), "--sequence-geometry-in", str(request_path),
                                "--sequence-geometry-out", str(result_path), *geometry_flags])
        results = {row["id"]: row for row in replay.read_json(result_path)}
        if results.keys() != windows.keys():
            raise ValueError("unexpected geometry audit window set")
        queries = [summarize(results[name], windows[name], baseline[name], metrics[name], use_rooms=use_rooms)
                   for name in retrieval.WINDOWS]
        report = {"cohort": cohort.label, "build_sessions": len(cohort.build), "seed": 1, "scored_sessions": len(queries),
                  "geometry": args.geometry,
                  "eligible_sessions": sum(q["passes_production_variation_gate"] for q in queries),
                  "baseline_raw_sha256": sha256(baseline_data), "regenerated_capture_sha256": sha256(capture_data),
                  "evaluator_sha256": sha256(args.eval.read_bytes()), "field_sha256": sha256(field_data),
                  "manifest_sha256": sha256(cohort.map_path.with_name("manifest.json").read_bytes()), "queries": queries}
        if args.raw_out:
            args.raw_out.write_text(json.dumps({"capture": entries, "request": windows, "results": results}, allow_nan=False),
                                    encoding="utf-8")
    args.out.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
