"""Private CI post-scoring. Only counts, distance summaries and fixed labels are returned."""
from collections import Counter
import csv
import json
import math
from pathlib import Path
import statistics
import subprocess
from tempfile import TemporaryDirectory
import time


NEAR_CM = 200.0
FAR_CM = 350.0
MAX_GAP_MS = 500
# Fixed before inspecting the private recording: the first ready window at or
# after each IMU distance, not necessarily at the distance itself.
MULTI_PROBE_MIN_CM = (0, 1200, 2000)
MULTI_PROBE_BUDGET_S = 120


class AuditError(ValueError):
    """Errors must contain no raw replay data."""


def _xy(x, y):
    try:
        point = (float(x), float(y))
        if all(math.isfinite(v) for v in point):
            return point
    except (TypeError, ValueError):
        pass
    raise AuditError("Malformed diagnostic point.")


def natural_report(track_path, session_name, runs, reference, entry_timestamps):
    """Actual published fixes in the unchanged natural arm. No latent particle IDs inferred."""
    from office_wall_replay import visual_alignment, visual_point
    times = [t for t, _ in reference]
    by_run = {i: [] for i in range(1, runs + 1)}
    with Path(track_path).open(encoding="utf-8", newline="") as stream:
        reader = csv.DictReader(stream)
        required = {"session", "run", "t_ms", "published", "converged", "est_x", "est_y", "ref_x", "ref_y"}
        if not required.issubset(reader.fieldnames or ()):
            raise AuditError("Missing natural replay columns.")
        for row in reader:
            if row["session"] != session_name:
                continue
            if row["ref_x"] or row["ref_y"] or row["published"] not in ("0", "1"):
                raise AuditError("Invalid natural blind report.")
            try:
                run, stamp = int(row["run"]), int(row["t_ms"])
            except (TypeError, ValueError):
                raise AuditError("Invalid natural run or tick.") from None
            if run not in by_run or (by_run[run] and stamp <= by_run[run][-1][0]):
                raise AuditError("Unexpected or nonchronological natural run.")
            shown = row["published"] == "1"
            if shown and row["converged"] != "1":
                raise AuditError("Published but not converged.")
            point = _xy(row["est_x"], row["est_y"]) if shown else None
            truth = visual_point(reference, times, stamp) if shown else None
            err = math.dist(point, truth) if point is not None and truth is not None else None
            by_run[run].append((stamp, shown, point, err))
    if not all(by_run.values()):
        raise AuditError("Incomplete natural replay.")

    first_errors = []
    first_alignment = Counter()
    near_delays = []
    first_fix_count = 0
    cases = dict(no_recent_aligned_report=0, recent_within_2m=0, recent_2_to_3_5m=0,
                 far_without_earlier_observed_near=0, near_then_far_contiguous_no_large_jump=0,
                 near_then_far_with_gap_or_jump=0)
    for rows in by_run.values():
        first = next((r for r in rows if r[1]), None)
        if first:
            first_fix_count += 1
            _, coverage = visual_alignment(reference, times, first[0])
            first_alignment[coverage] += 1
            if first[3] is not None:
                first_errors.append(first[3])
        else:
            first_alignment["no_publication"] += 1
        first_near = next((r for r in rows if r[3] is not None and r[3] <= NEAR_CM), None)
        if first_near is not None:
            near_delays.append((first_near[0] - rows[0][0]) / 1000)
        for entry in entry_timestamps:
            prior = [r for r in rows if r[0] < entry]
            last = next((i for i in reversed(range(len(prior))) if prior[i][3] is not None), None)
            if last is None or entry - prior[last][0] > 1000:
                case = "no_recent_aligned_report"
            elif prior[last][3] <= NEAR_CM:
                case = "recent_within_2m"
            elif prior[last][3] <= FAR_CM:
                case = "recent_2_to_3_5m"
            else:
                # From the last observed near point to the last observed far point only.
                near = next((i for i in reversed(range(last)) if prior[i][3] is not None
                             and prior[i][3] <= NEAR_CM), None)
                if near is None:
                    case = "far_without_earlier_observed_near"
                else:
                    contiguous = all(a[3] is not None and b[3] is not None
                                     and 0 < b[0] - a[0] <= MAX_GAP_MS and math.dist(a[2], b[2]) <= 300
                                     for a, b in zip(prior[near:last], prior[near + 1:last + 1]))
                    case = "near_then_far_contiguous_no_large_jump" if contiguous else "near_then_far_with_gap_or_jump"
            cases[case] += 1
    return {"runs": runs, "runs_with_publication": first_fix_count, "first_publish_scored": len(first_errors),
            "first_publish_alignment": dict(sorted(first_alignment.items())),
            "first_publish_near": sum(e <= NEAR_CM for e in first_errors),
            "first_publish_median_m": statistics.median(first_errors) / 100 if first_errors else None,
            "runs_ever_scored_near": len(near_delays),
            "first_observed_near_median_s": statistics.median(near_delays) if near_delays else None,
            "entry_cases": cases}


def _arm(arm, actual, mapped):
    points = [_xy(p["x"], p["y"]) for p in arm["endpoints"]]
    scores = arm["errorsUT"]
    top = [_xy(p["x"], p["y"]) for p in arm["topFive"]]
    if len(points) != len(scores) or len(top) > 5 or len(points) != len(set(points)):
        raise AuditError("Malformed diagnostic ranking.")
    if any(v is not None and (not isinstance(v, (float, int)) or not math.isfinite(v)) for v in scores):
        raise AuditError("Malformed diagnostic scores.")
    feasible = {p for p, score in zip(points, scores) if score is not None}
    if not set(top).issubset(feasible) or not set(points).issubset(mapped):
        raise AuditError("Inconsistent diagnostic ranking.")
    near = lambda p: math.dist(p, actual) <= NEAR_CM
    if not mapped:
        category = "empty_map"
    elif not any(map(near, mapped)):
        category = "no_mapped_endpoint_near"
    elif not points:
        category = "no_scored_search"
    elif not any(map(near, points)):
        category = "near_endpoint_not_tested"
    elif not any(map(near, feasible)):
        category = "near_tested_not_feasible"
    elif not any(map(near, top)):
        category = "near_feasible_not_top5"
    else:
        category = "near_top5"
    return {"stage": category, "top1": any(map(near, top[:1])), "top3": any(map(near, top[:3])),
            "top5": any(map(near, top)), "ranked_count": len(top)}


def score_sidecar(data, session_name, reference, entry_timestamps):
    """One seed, first ready sequence at its sampled motion timestamp. Never natural mode lineage."""
    return _score_sidecar(data, session_name, reference, entry_timestamps)


def _score_sidecar(data, session_name, reference, entry_timestamps, seen=None, minimum_cm=0):
    from office_wall_replay import visual_alignment

    if not isinstance(data, list) or len(data) != 1 or data[0].get("session") != session_name:
        raise AuditError("Incomplete or unexpected sequence audit.")
    entry = data[0]
    audit = entry.get("audit")
    if audit is None:
        return {"status": "no_ready_query"}
    if minimum_cm:
        distance = audit.get("distanceCm")
        if not isinstance(distance, (float, int)) or not math.isfinite(distance) or distance < minimum_cm:
            return {"status": "invalid_probe_distance"}
    stamp = entry.get("observationMs")
    magnetic = entry.get("magneticSampleMs")
    if not isinstance(stamp, int) or not isinstance(magnetic, int) or not 0 <= stamp - magnetic <= 250:
        return {"status": "no_fresh_sample_alignment"}
    # The endpoint describes the last sampled motion pose, not a later callback.
    samples = audit.get("samples") or []
    if not samples or samples[-1].get("motionMs") != stamp or samples[-1].get("magneticMs") != magnetic:
        return {"status": "no_fresh_sample_alignment"}
    # Higher distance thresholds can independently select the same ready window.
    if seen is not None and stamp in seen:
        return {"status": "duplicate_sampled_tick"}
    timing = {"later_entries": sum(t > stamp for t in entry_timestamps), "entries": len(entry_timestamps)}
    truth, coverage = visual_alignment(reference, [t for t, _ in reference], stamp)
    if truth is None:
        result = {"status": "no_visual_alignment", "visual_alignment": coverage, **timing}
    else:
        mapped = {_xy(p["x"], p["y"]) for p in audit["mappedEndpoints"]}
        result = {"status": "scored", **timing, **{key: _arm(audit[key], truth, mapped)
                                                 for key in ("bounded", "exhaustive")}}
    if seen is not None:
        seen.add(stamp)
    return result


def _run_sidecar(prefix, flags, audit_path, target_session, reference, entry_timestamps,
                 env, timeout, minimum_cm=0, seen=None):
    distance_flags = ["--sequence-audit-min-cm", str(minimum_cm)] if minimum_cm else []
    try:
        result = subprocess.run([*prefix, *flags, "--sequence-audit-out", str(audit_path), *distance_flags],
                                env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                timeout=timeout)
    except subprocess.TimeoutExpired:
        return {"status": "timed_out"}
    except OSError:
        return {"status": "evaluator_unavailable"}
    if result.returncode or not audit_path.is_file():
        return {"status": "evaluator_unavailable"}
    try:
        with audit_path.open(encoding="utf-8") as stream:
            return _score_sidecar(json.load(stream), target_session.name, reference, entry_timestamps, seen, minimum_cm)
    except (ValueError, KeyError, TypeError, AttributeError, OSError):
        return {"status": "invalid_sidecar"}


def _cached_swift_prefix(prefix):
    # The first probe keeps the caller's build behavior. Later ones reuse that
    # executable with the identical package, configuration and scratch path.
    if len(prefix) >= 3 and Path(prefix[0]).name == "swift" and prefix[1] == "run" and "--skip-build" not in prefix:
        return [*prefix[:2], "--skip-build", *prefix[2:]]
    return prefix


def _arm_totals(probes, key):
    return {"scored": len(probes),
            **{metric: sum(p[key][metric] for p in probes) for metric in ("top1", "top3", "top5")},
            "stages": dict(sorted(Counter(p[key]["stage"] for p in probes).items()))}


def _multi_sidecar(prefix, flags, work, target_session, reference, entry_timestamps, env):
    seen, probes = set(), []
    states = Counter()
    alignment = Counter()
    deadline = time.monotonic() + MULTI_PROBE_BUDGET_S
    cached = prefix
    for index, minimum_cm in enumerate(MULTI_PROBE_MIN_CM):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            states["budget_not_attempted"] += len(MULTI_PROBE_MIN_CM) - index
            break
        probe = _run_sidecar(cached, flags, work / f"query-{index}.json", target_session, reference,
                             entry_timestamps, env, remaining, minimum_cm=minimum_cm, seen=seen)
        status = probe["status"]
        states[status] += 1
        if status == "scored":
            alignment["aligned"] += 1
            probes.append(probe)
        elif status == "no_visual_alignment":
            alignment[probe["visual_alignment"]] += 1
        if index == 0 and status == "evaluator_unavailable":
            # An archived evaluator may not accept/write the core audit output.
            # Keep its natural result and do not interpret absent probes as misses.
            states["evaluator_not_attempted"] += len(MULTI_PROBE_MIN_CM) - 1
            break
        if status in {"scored", "no_ready_query", "no_visual_alignment", "no_fresh_sample_alignment"}:
            cached = _cached_swift_prefix(prefix)
    before = [p for p in probes if p["later_entries"]]
    # Fresh attempts include repeats, whether or not truth could be aligned.
    fresh = states["scored"] + states["no_visual_alignment"] + states["duplicate_sampled_tick"]
    unavailable = {"unavailable": "evaluator_unavailable"} if states["evaluator_not_attempted"] else {}
    return {"status": "multi_query", "planned": len(MULTI_PROBE_MIN_CM), **unavailable,
            "attempted": len(MULTI_PROBE_MIN_CM) - states["budget_not_attempted"] - states["evaluator_not_attempted"],
            "ready_attempts": fresh + states["no_fresh_sample_alignment"],
            "fresh_attempts": fresh,
            "unique_fresh": fresh - states["duplicate_sampled_tick"],
            "aligned": len(probes), "aligned_before_an_entry": len(before),
            "query_states": dict(sorted(states.items())),
            "visual_alignment": dict(sorted(alignment.items())),
            "arms": {key: {"all_aligned": _arm_totals(probes, key), "before_an_entry": _arm_totals(before, key)}
                     for key in ("bounded", "exhaustive")}}


def sidecar_report(swift_command_prefix, map_path, survey_dirs, target_session, reference, env, private_root,
                   entry_timestamps, *, multi_query=False):
    """Opt-in multi-probe uses one seed and a shared runtime budget; default remains one query."""
    with TemporaryDirectory(prefix="cold-audit-", dir=private_root) as tmp:
        flags = ["--map", str(map_path), "--build", ",".join(map(str, survey_dirs)), "--test", str(target_session),
                 "--map-build", "production", "--motion", "pdr-imu", "--no-reference", "--no-ble", "--rooms",
                 "--carry-motion", "--blind-track", "--cold-sequence", "0", "--runs", "1"]
        # Never capture or publish command output or private audit contents.
        clean_env = {k: v for k, v in env.items() if k not in {"HPASS_URL", "HPASS_KEY"}}
        root = Path(tmp)
        if multi_query:
            return _multi_sidecar(swift_command_prefix, flags, root, target_session, reference, entry_timestamps, clean_env)
        return _run_sidecar(swift_command_prefix, flags, root / "query.json", target_session, reference,
                            entry_timestamps, clean_env, 600)


def _alignment_counts(counts):
    return ", ".join(f"{label}: {count}" for label, count in counts.items()) or "none"


def _multi_report_lines(sidecar):
    summary = ("Passive magnetic sequence probes (one seed, correlated windows; 2 m endpoint proximity, "
               "not natural particle survival or same-corridor proof): "
               f"{sidecar['attempted']}/{sidecar['planned']} attempted; {sidecar['ready_attempts']} ready, "
               f"{sidecar['fresh_attempts']} fresh, {sidecar['unique_fresh']} unique fresh, "
               f"{sidecar['aligned']} truth-aligned, {sidecar['aligned_before_an_entry']} truth-aligned "
               "before at least one labeled entry.")
    states = ", ".join(f"{key}: {count}" for key, count in sidecar["query_states"].items())
    lines = [summary, f"  Query outcomes: {states}."]
    if "visual_alignment" in sidecar:
        lines.append("  Visual coverage (unique fresh probes): " + _alignment_counts(sidecar["visual_alignment"]) + ".")
    if sidecar.get("unavailable"):
        return lines + ["  Probe unavailable: evaluator did not provide a usable audit output."]
    for key, subsets in sidecar["arms"].items():
        for scope, stats in subsets.items():
            stages = ", ".join(f"{stage}: {count}" for stage, count in stats["stages"].items()) or "none"
            lines.append(f"  {key} ({scope}): near at top 1/3/5: "
                         f"{stats['top1']}/{stats['top3']}/{stats['top5']} across {stats['scored']} aligned queries; "
                         f"stages: {stages}.")
    return lines


def report_lines(natural, sidecar):
    norm = lambda x: "n/a" if x is None else f"{x:.2f}"
    cases = natural["entry_cases"]
    lines = [
        (f"Natural reported point at first publication: {natural['first_publish_near']} within 2 m / "
         f"{natural['first_publish_scored']} truth-aligned / {natural['runs_with_publication']} with a point / "
         f"{natural['runs']} seeds; median first-point error {norm(natural['first_publish_median_m'])} m. "
         f"Ever observed within 2 m: {natural['runs_ever_scored_near']}/{natural['runs']}; median time from first "
         f"replay tick to first observed near point (successful seeds only): {norm(natural['first_observed_near_median_s'])} s."),
        ("Pre-entry classifications (entries × seeds): " + ", ".join(f"{k}: {v}" for k, v in cases.items()) + "."),
    ]
    if "first_publish_alignment" in natural:
        lines.append("First publication visual coverage (per seed): "
                     + _alignment_counts(natural["first_publish_alignment"]) + ".")
    if sidecar["status"] == "multi_query":
        return lines + _multi_report_lines(sidecar)
    lines.append("Separate first-ready magnetic sequence probe (one seed, 2 m endpoint proximity, not natural "
                 "particle survival or same-corridor proof): " + sidecar["status"] + ".")
    if "visual_alignment" in sidecar:
        lines.append("  Visual coverage: " + sidecar["visual_alignment"] + ".")
    if "later_entries" in sidecar:
        lines.append(f"  Probe strictly preceded {sidecar['later_entries']}/{sidecar['entries']} labeled entries.")
    if sidecar["status"] == "scored":
        for key in ("bounded", "exhaustive"):
            s = sidecar[key]
            lines.append(f"  {key}: {s['stage']}; near in ranked top 1/3/5: "
                         + "/".join("yes" if s[k] else "no" for k in ("top1", "top3", "top5")) + ".")
    return lines
