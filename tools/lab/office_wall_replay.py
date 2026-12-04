#!/usr/bin/env python3
"""Paired, camera-off office-v1 dev replay; only aggregate metrics leave the temp directory."""
import argparse
from bisect import bisect_left
from collections import Counter
import csv
import io
import json
import math
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import zipfile


HEADING = "### Office-v1 paired replay (camera off; report only)"
PRIVATE_ENV = {"HPASS_URL", "HPASS_KEY"}
REPLAY_JUMP_REASONS = {"cluster_switch", "challenger_relocation", "recovery_after_lost",
                       "reacquisition", "coast_reanchor", "wall_stall_reanchor", "wall_stall_sidestep",
                       "display_stall_local_recovery"}


class ReplayError(Exception):
    """A diagnostic safe to print without exposing request or session contents."""


class DatasetAccessDenied(ReplayError):
    pass


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def download_dev(root, extra_live=()):
    base = os.environ.get("HPASS_URL", "").rstrip("/")
    token = os.environ.get("HPASS_KEY", "")
    if not base or not token:
        raise DatasetAccessDenied("Set HPASS_URL (HTTPS) and HPASS_KEY in the environment.")
    if "://" not in base:
        base = "https://" + base
    parsed = urllib.parse.urlsplit(base)
    if parsed.scheme != "https" or not parsed.hostname or parsed.username is not None:
        raise ReplayError("HPASS_URL must be an HTTPS server address.")
    opener = urllib.request.build_opener(NoRedirect())

    def get(path):
        req = urllib.request.Request(base + path, headers={
            "Authorization": "Bearer " + token, "User-Agent": "HPASS-Office-Replay/1.0"})
        try:
            with opener.open(req, timeout=60) as response:
                if response.status != 200:
                    raise ReplayError(f"Dataset endpoint returned HTTP {response.status}")
                return response.read()
        except urllib.error.HTTPError as exc:
            if exc.code in (401, 403):
                raise DatasetAccessDenied(f"Dataset endpoint returned HTTP {exc.code}") from None
            raise ReplayError(f"Dataset endpoint returned HTTP {exc.code}") from None
        except (urllib.error.URLError, TimeoutError) as exc:
            raise ReplayError(f"Dataset endpoint unavailable ({type(exc).__name__})") from None

    dataset = json.loads(get("/api/datasets"))
    if dataset.get("id") != "office-v1":
        raise ReplayError("The server did not return office-v1.")
    map_id = dataset["map"]["map_id"]
    map_path = root / "map.json"
    map_path.write_bytes(get("/api/maps/" + urllib.parse.quote(map_id, safe="")))
    survey, live = [], []
    holdout = {row["name"] for row in dataset["sets"].get("holdout", [])
               if isinstance(row, dict) and "name" in row}
    for row in dataset["sets"]["dev"]:
        if row["map_id"] != map_id:
            continue
        kind, name, file = row["kind"], row["name"], row["file"]
        if kind != "live" and not (kind == "survey" and row["reference"] == "survey_anchor_registered"):
            continue
        if not re.fullmatch(r"[A-Za-z0-9_-]+", name) or file != name + ".zip":
            raise ReplayError("Unexpected dev session name.")
        dst = root / name
        dst.mkdir()
        # No visual data enters the live replay; the loader expects an ARKit CSV, so provide only its header.
        allow = {"imu.csv", "mag_raw.csv", "meta.json"}
        if kind == "survey":
            allow |= {"arkit_pose.csv", "anchors.csv", "quality.json", "heading.csv", "ble.csv",
                      "signs.csv", "marks.csv", "device.csv", "depth_lateral.csv", "baro.csv", "pedometer.csv"}
        else:
            allow.add("ui.csv")  # Optional, observed UI diagnostics only; never used as a replay input.
            if row.get("reference") == "visual_review_absolute":
                allow.add("review.csv")  # Read only by the post-replay scorer.
        with zipfile.ZipFile(io.BytesIO(get("/api/sessions/" + urllib.parse.quote(file, safe="")))) as archive:
            for member in archive.infolist():
                leaf = Path(member.filename).name
                if not member.is_dir() and leaf in allow:
                    with (dst / leaf).open("xb") as out, archive.open(member) as src:
                        shutil.copyfileobj(src, out)
        if kind == "live":
            (dst / "arkit_pose.csv").write_text("t_ms\n", encoding="utf-8")
        required = ["imu.csv", "arkit_pose.csv"] + (["anchors.csv"] if kind == "survey" else [])
        if not all((dst / name).is_file() for name in required):
            raise ReplayError(f"A {kind} archive is missing replay inputs.")
        (survey if kind == "survey" else live).append(dst)
    if not survey or not live:
        raise ReplayError("No eligible dev survey or live sessions.")
    # Extra live runs outside office-v1 (e.g. the latest field test): same camera-off inputs, reported separately.
    extra = []
    for name in extra_live:
        if not re.fullmatch(r"mag_[0-9]{8}_[0-9]{6}_files", name):
            raise ReplayError("Unexpected extra live session name.")
        if name in holdout:
            raise ReplayError("An extra replay session is in the sealed holdout.")
        try:
            archive_bytes = get("/api/sessions/" + urllib.parse.quote(name + ".zip", safe=""))
        except DatasetAccessDenied:
            # Keep dev measurable, but never identify a fixture from a partial extra cohort.
            # Do not retry or change the token.
            continue
        dst = root / "extra" / name
        dst.mkdir(parents=True)
        with zipfile.ZipFile(io.BytesIO(archive_bytes)) as archive:
            for member in archive.infolist():
                leaf = Path(member.filename).name
                if not member.is_dir() and leaf in {"imu.csv", "mag_raw.csv", "meta.json", "ui.csv", "review.csv"}:
                    with (dst / leaf).open("xb") as out, archive.open(member) as src:
                        shutil.copyfileobj(src, out)
        (dst / "arkit_pose.csv").write_text("t_ms\n", encoding="utf-8")
        if not (dst / "imu.csv").is_file():
            raise ReplayError("An extra live archive is missing replay inputs.")
        extra.append(dst)
    return map_path, survey, live, extra, map_id


def published_ui_summary(sessions):
    """Summarize actual published positions, not track.csv candidates or visual review."""
    known_reasons = REPLAY_JUMP_REASONS | {"manual_fix", "visual_fix"}
    known_states = {"searching", "tracking", "lost", "coasting"}
    states, jumps = Counter(), Counter()
    files = ticks = shown = converged = 0
    for session in sessions:
        path = session / "ui.csv"
        if not path.is_file():
            continue
        before = ticks
        with path.open(newline="", encoding="utf-8") as stream:
            for row in csv.DictReader(stream):
                ticks += 1
                shown += bool(row["x_cm"] and row["y_cm"])
                converged += row["converged"] == "1"
                state = row["loc_state"]
                states[state if state in known_states else "unknown"] += 1
                reason = row["jump_reason"]
                if reason:
                    jumps[reason if reason in known_reasons else "unknown"] += 1
        files += ticks > before
    if not ticks:
        return None  # Old or header-only logs are missing observations, not zero jumps.
    return {"sessions": files, "ticks": ticks, "shown_share": round(shown / ticks, 3),
            "converged_share": round(converged / ticks, 3), "states": dict(states),
            "jumps_gt_3m": sum(jumps.values()), "jump_reasons": dict(jumps)}


def stall_windows(rows):
    """One stall per plateau: >=100 cm PDR with <30 cm reported path.

    Do not bridge an unreported fix or a timestamp gap. Old, untimed exports
    cannot establish continuity and are unavailable, not zero.
    """
    if any(row[2] is None for row in rows):
        return None
    windows = []
    pdr_cm = shown_cm = 0.0
    start = 1
    for i, ((a, p, t, _), (b, q, u, _)) in enumerate(zip(rows, rows[1:]), start=1):
        contiguous = p is not None and q is not None and 0 < u - t <= 2500
        if contiguous:
            shown_cm += math.dist(p, q)
        if not contiguous or shown_cm >= 30:
            if pdr_cm >= 100:
                windows.append(range(start, i))
            pdr_cm = shown_cm = 0.0
            start = i + 1
            continue
        pdr_cm += math.dist(a, b)
    if pdr_cm >= 100:
        windows.append(range(start, len(rows)))
    return windows


def stall_count(rows):
    windows = stall_windows(rows)
    return None if windows is None else len(windows)


def stall_class(rows, window, motion, coast):
    # A plateau votes once, using the dominant contact by PDR distance.
    # No contact is not a vote for wall/furniture; missing telemetry is not a negative.
    contacts = Counter()
    measured = slide = lateral = below_gate = False
    states = set()
    for i in window:
        distance = math.dist(rows[i - 1][0], rows[i][0])
        if distance <= 0:
            continue
        if coast is not None:
            states.add(coast[i - 1])
        if not motion[i]:
            continue
        obstacle, approach, tried, shifted, missed = motion[i].split(":")
        measured = True
        if obstacle != "none":
            contacts[obstacle, approach] += distance
        slide |= tried == "1"
        lateral |= shifted == "1"
        below_gate |= missed == "1"
    obstacle, approach = min(contacts, key=lambda k: (-contacts[k], k)) if contacts else (
        ("none", "none") if measured else ("unavailable", "unavailable"))
    state = "mixed" if len(states) == 2 else "coast" if True in states else "tracking" if states else "unavailable"

    def flag(seen):
        return ("yes" if seen else "no") if measured else "unavailable"

    return obstacle, approach, flag(slide), flag(lateral), flag(below_gate), state


def visual_reference(session):
    """Read only timestamp/map truth from the visual sidecar, never its recorded estimates."""
    path = session / "review.csv"
    if not path.is_file():
        return []
    points = {}
    with path.open(newline="", encoding="utf-8") as stream:
        for row in csv.DictReader(stream):
            try:
                time = int(row["t_ms"])
                point = float(row["truth_x_cm"]), float(row["truth_y_cm"])
            except (KeyError, TypeError, ValueError):
                continue
            if all(math.isfinite(value) for value in point):
                points[time] = point
    return sorted(points.items())


def visual_point(ref, times, time):
    if time is None:
        return None
    i = bisect_left(times, time)
    if i < len(times) and times[i] == time:
        return ref[i][1]
    if i == 0 or i == len(times) or times[i] - times[i - 1] > 500:
        return None
    fraction = (time - times[i - 1]) / (times[i] - times[i - 1])
    return tuple(a + fraction * (b - a) for a, b in zip(ref[i - 1][1], ref[i][1]))


def moving_plateaus(rows, truth):
    for window in stall_windows(rows) or ():
        start, end = window.start - 1, window.stop - 1
        if all(p is not None for p in truth[start:end + 1]) and math.dist(truth[start], truth[end]) >= 100:
            yield start, end


def visual_stats(tracks, references, door_tracks=None, door_session=None):
    """Score only time-aligned map truth, never fit the reference to the estimate."""
    errors, truth_tracks = [], set()
    possible = 0
    regression = Counter()
    for (session, run), rows in tracks.items():
        ref = references.get(session, ())
        times = [t for t, _ in ref]
        if not times:
            continue
        truth_tracks.add(session)

        truth = [visual_point(ref, times, row[2]) for row in rows]
        for (_, shown, _, _), actual in zip(rows, truth):
            if actual is not None:
                possible += 1
                if shown is not None:
                    errors.append(math.dist(shown, actual) / 100)
        if session == door_session:
            regression["runs"] += 1
            regression["matched_ticks"] += sum(p is not None for p in truth)
            regression["reported_ticks"] += sum(p is not None and row[1] is not None
                                                for row, p in zip(rows, truth))
            # Do not count standing still, gaps in visual truth, or lack of a published fix
            # as a recovered stall. Count only plateaus backed by actual movement.
            stalls = sum(1 for _ in moving_plateaus(rows, truth))
            regression["stalls"] += stalls
            regression["runs_with_stall"] += int(stalls > 0)
            if door_tracks is not None:
                door_tracks[session, run] = rows

    errors.sort()
    return {
        "median_m": statistics.median(errors) if errors else None,
        "p90_m": errors[math.ceil(0.9 * len(errors)) - 1] if errors else None,
        "scored": len(errors), "eligible": possible, "sessions": len(truth_tracks),
        "door_regression": dict(regression) if regression else None,
    }


def door_entry_polygon(map_path):
    """Resolve the preexisting anonymized room label locally, never emit geometry."""
    try:
        units = json.loads(map_path.read_text(encoding="utf-8")).get("units", [])
        matches = [unit for unit in units if any(
            str(unit.get(key, "")).strip().casefold() == "r3" for key in ("id", "name")
        )]
        if len(matches) != 1:
            return None
        coords = [float(v) for v in matches[0]["polygon"]]
        if len(coords) < 6 or len(coords) % 2 or not all(map(math.isfinite, coords)):
            return None
        return list(zip(coords[::2], coords[1::2]))
    except (OSError, AttributeError, KeyError, ValueError, TypeError):
        return None


def point_in_polygon(point, polygon):
    x, y = point
    inside = False
    for (ax, ay), (bx, by) in zip(polygon, polygon[1:] + polygon[:1]):
        if (ay > y) != (by > y) and x < ax + (bx - ax) * (y - ay) / (by - ay):
            inside = not inside
    return inside


def labeled_entry_times(reference, polygon):
    if polygon is None:
        return []
    inside = [point_in_polygon(point, polygon) for _, point in reference]
    entries = []
    times = [t for t, _ in reference]
    for i in range(3, len(reference) - 2):
        span = times[i - 3:i + 3]
        if (not any(inside[i - 3:i]) and all(inside[i:i + 3])
                and all(0 < b - a <= 500 for a, b in zip(span, span[1:]))):
            entries.append(times[i])
    return entries


def select_door_fixture(live, extra, reviews, polygon, map_id):
    """Resolve one eligible authorized recording in memory, without exporting identifiers."""
    if polygon is None:
        return None, (), "room geometry unavailable"
    matches = []
    for session in live + extra:
        reference = reviews.get(session, ())
        if not reference:
            continue
        if session in extra:
            # Unlike dev, extra sessions have no manifest map ID and provenance.
            # review.csv contains map-absolute truth; bind it to this exact map
            # rather than guessing from coordinate overlap alone.
            try:
                meta = json.loads((session / "meta.json").read_text(encoding="utf-8"))
            except (OSError, ValueError):
                continue
            if not isinstance(meta, dict) or not map_id or meta.get("map_id") != map_id:
                continue
        if entries := labeled_entry_times(reference, polygon):
            matches.append((session, entries))
    if not matches:
        return None, (), "no authorized map-aligned visual room transition"
    if len(matches) != 1:
        return None, (), "multiple authorized visual room fixtures"
    session, entries = matches[0]
    if sum(other.name == session.name for other in live + extra) != 1:
        return None, (), "ambiguous recording labels"
    return session, entries, None


def labeled_entry_regression(baseline, candidate, reference, polygon):
    """Compare entry against map-aligned truth. Only counts, never times, leave CI."""
    if polygon is None:
        return None
    entries = labeled_entry_times(reference, polygon)
    times = [t for t, _ in reference]
    if not entries:
        return {"entries": 0}
    result = {"entries": len(entries)}
    for label, tracks in (("baseline", baseline), ("candidate", candidate)):
        matched = observed = ever_near = prior_observed = 0
        approach_errors = []
        for rows in tracks.values():
            for entry in entries:
                # Truth is consulted only here, after blind replay. Measure
                # same-time error on the last aligned report in the preceding
                # second. Larger errors can require upstream localization
                # rather than a short correction at the doorway.
                prior = []
                for _, reported, stamp, _ in rows:
                    if stamp is None or stamp >= entry or reported is None:
                        continue
                    actual = visual_point(reference, times, stamp)
                    if actual is not None:
                        prior.append((stamp, math.dist(reported, actual) / 100))
                if prior:
                    prior_observed += 1
                    ever_near += int(any(error <= 2 for _, error in prior))
                    stamp, error = prior[-1]
                    if entry - stamp <= 1000:
                        approach_errors.append(error)
                # Three seconds after visual entry: must publish inside the room,
                # near aligned ground truth, without arrival via a >3 m jump.
                segment = [(r[2], r[1]) for r in rows if r[2] is not None
                           and entry - 1000 <= r[2] <= entry + 3000 and r[1] is not None]
                approach = [point for time, point in segment if time < entry]
                if not approach:
                    continue
                if any(time >= entry and (p := visual_point(reference, times, time)) is not None
                       and point_in_polygon(p, polygon) for time, _ in segment):
                    observed += 1
                # Examine the first crossing itself. An in-room update after
                # a jump or reporting gap can never retroactively pass entry.
                if point_in_polygon(segment[0][1], polygon):
                    continue
                for (previous_t, previous), (time, point) in zip(segment, segment[1:]):
                    if point_in_polygon(previous, polygon) or not point_in_polygon(point, polygon):
                        continue
                    truth = visual_point(reference, times, time)
                    if (time >= entry and 0 < time - previous_t <= 500
                            and math.dist(previous, point) <= 300
                            and truth is not None and point_in_polygon(truth, polygon)
                            and math.dist(point, truth) <= 200):
                        matched += 1
                    break
        result[label] = {"matched": matched, "observed": observed, "eligible": len(entries) * len(tracks),
                         "approach": {
                             "scored": len(approach_errors),
                             "median_m": statistics.median(approach_errors) if approach_errors else None,
                             "within_1_5m": sum(error <= 1.5 for error in approach_errors),
                             "over_3_5m": sum(error > 3.5 for error in approach_errors),
                             "ever_within_2m": ever_near, "prior_observed": prior_observed,
                         }}
    return result


def paired_door_regression(baseline, candidate, reference, diagnostics=None):
    """Did the candidate advance at the same times as each reproduced baseline plateau?"""
    progress = Counter(reproduced=0, cleared=0, unresolved=0, unobserved=0)
    phases = Counter()
    times = [t for t, _ in reference]
    for key, rows in baseline.items():
        truth = [visual_point(reference, times, row[2]) for row in rows]
        other = candidate.get(key, [])
        for start, end in moving_plateaus(rows, truth):
            progress["reproduced"] += 1
            first_t, last_t = rows[start][2], rows[end][2]
            if diagnostics is not None:
                observed = {status for time, status in diagnostics.get(key, ()) if first_t <= time <= last_t}
                for status in observed:
                    phases[status] += 1
                if not observed:
                    phases["no_recovery_marker"] += 1
            segment = [r for r in other if r[2] is not None and first_t <= r[2] <= last_t]
            if (len(segment) < 2 or segment[0][2] - first_t > 500 or last_t - segment[-1][2] > 500
                    or any(r[1] is None for r in segment)
                    or any(b[2] - a[2] > 500 for a, b in zip(segment, segment[1:]))):
                progress["unobserved"] += 1
                continue
            # Never call a missing fix, another frozen dot, or a large reappearance a clear.
            if (math.dist(segment[0][1], segment[-1][1]) >= 30
                    and all(math.dist(a[1], b[1]) <= 300 for a, b in zip(segment, segment[1:]))
                    and math.dist(segment[-1][1], truth[end]) < math.dist(rows[end][1], truth[end])):
                progress["cleared"] += 1
            else:
                progress["unresolved"] += 1
    result = dict(progress)
    if diagnostics is not None:
        result["window_states"] = dict(phases)
    return result


def paired_jump_windows(baseline, candidate):
    """Compare replay jumps with the existing convergence/300 cm definition.

    Match only within the same run; overlapping but unequal report windows
    remain unresolved. Even exact windows establish timing, not causal identity.
    """
    if baseline.keys() != candidate.keys():
        raise ReplayError("Mismatched paired replay run sets.")
    counts = Counter()
    transitions = Counter()

    def capture(rows):
        times = [row[2] for row in rows]
        if any(t is None for t in times) or any(a >= b for a, b in zip(times, times[1:])):
            return None
        fixes = [(t, point, reason) for _, point, t, reason in rows if point is not None]
        if any(not all(map(math.isfinite, point)) for _, point, _ in fixes):
            return None
        return {(a[0], b[0]): (a[1], b[1], b[2] if math.dist(a[1], b[1]) > 300 else None)
                for a, b in zip(fixes, fixes[1:])}

    for key in baseline:
        a, b = capture(baseline[key]), capture(candidate[key])
        if a is None or b is None:
            counts["invalid_timing_or_position_tracks"] += 1
            continue
        counts["valid_tracks"] += 1
        for label, own, other in (("baseline", a, b), ("candidate", b, a)):
            other_jumps = [(start, end) for (start, end), (_, _, reason) in other.items() if reason is not None]
            for (start, end), (a_pos, b_pos, reason) in own.items():
                if reason is None:
                    continue
                counts[f"{label}_jumps"] += 1
                if (start, end) in other:
                    other_a, other_b, opposite = other[start, end]
                    if opposite is None:
                        counts[f"{label}_only_on_same_report_window"] += 1
                    elif label == "baseline":
                        counts["both_jump_on_same_report_window"] += 1
                        # Similar endpoints are descriptive only; no tolerance is used
                        # to accept a jump, align truth, or score a doorway crossing.
                        similar = math.dist(a_pos, other_a) <= 50 and math.dist(b_pos, other_b) <= 50
                        transitions[reason, opposite, similar] += 1
                elif any(start < other_end and other_start < end for other_start, other_end in other_jumps):
                    counts[f"{label}_overlapping_jump_window"] += 1
                else:
                    counts[f"{label}_unmatched_window"] += 1
    return {"counts": dict(counts),
            "reason_transitions": [{"baseline": a, "candidate": b, "endpoints_within_0_5m": similar, "count": n}
                                   for (a, b, similar), n in sorted(transitions.items())]}


def aggregate(path, expected, references=None, door_tracks=None, door_diagnostics=None, *,
              door_session=None, jump_tracks=None):
    tracks = {}
    coast_states = {}
    motion_states = {}
    heading_spread = []
    wall_hits = wall_trials = 0
    with path.open(newline="", encoding="utf-8") as stream:
        reader = csv.DictReader(stream)
        has_jump_reasons = "jump_reason" in (reader.fieldnames or ())
        has_coasting = "coasting" in (reader.fieldnames or ())
        has_wall_motion = "wall_motion" in (reader.fieldnames or ())
        for row in reader:
            if row["ref_x"] or row["ref_y"]:
                raise ReplayError("Unexpected reference data in no-reference replay.")
            if value := row.get("heading_spread_deg"):
                spread = float(value)
                if math.isfinite(spread) and spread >= 0:
                    heading_spread.append(spread)
            hits, trials = row.get("wall_hits"), row.get("wall_trials")
            if hits or trials:
                if not hits or not trials:
                    raise ReplayError("Invalid replay wall-hit counts.")
                hits, trials = int(hits), int(trials)
                if not 0 <= hits <= trials or trials == 0:
                    raise ReplayError("Invalid replay wall-hit counts.")
                wall_hits += hits
                wall_trials += trials
            key = (row["session"], int(row["run"]))
            pdr = (float(row["odo_x"]), float(row["odo_y"]))
            shown = (float(row["est_x"]), float(row["est_y"])) if row["converged"] == "1" else None
            t = row.get("t_ms")
            reason = row.get("jump_reason")
            if reason not in REPLAY_JUMP_REASONS:
                reason = "unattributed" if has_jump_reasons else "unavailable"
            if door_diagnostics is not None and key[0] == door_session and t:
                phase = row.get("display_recovery")
                if phase in {"local_support", "waiting_motion", "no_safe_mode", "local_probe", "recovered"}:
                    door_diagnostics.setdefault(key, []).append((int(t), phase))
            tracks.setdefault(key, []).append((pdr, shown, int(t) if t else None, reason))
            if has_wall_motion:
                sample = row["wall_motion"]
                if sample and not re.fullmatch(r"(?:wall|furniture|unknown|none):"
                                               r"(?:head_on|grazing|unknown|none):[01]:[01]:[01]", sample):
                    raise ReplayError("Invalid replay wall-motion classification.")
                motion_states.setdefault(key, []).append(sample)
            if has_coasting:
                state = row["coasting"]
                if state not in {"0", "1"}:
                    raise ReplayError("Invalid replay coast state.")
                coast_states.setdefault(key, []).append(state == "1")
    if tracks.keys() != expected:
        raise ReplayError(f"Incomplete replay: got {len(tracks)} tracks, expected {len(expected)}.")
    if jump_tracks is not None:
        jump_tracks.update(tracks)
    jumps = Counter()
    gap_jumps = reported = ticks = tracks_with_fix = 0
    fused_cm, paired_pdr_cm, all_pdr_cm = 0., 0., 0.
    first_fix_s, first_fix_m = [], []
    stalls = 0
    classes = Counter()
    coast_ms = total_ms = 0
    longest_coast_cm = 0.0
    coast_available = has_coasting
    for key, rows in tracks.items():
        windows = stall_windows(rows)
        stalls = None if stalls is None or windows is None else stalls + len(windows)
        if windows is not None and has_wall_motion:
            for window in windows:
                classes[stall_class(rows, window, motion_states[key], coast_states.get(key))] += 1
        odometry = [row[0] for row in rows]
        if has_coasting:
            # A replay row's state holds until the next row of the same run.
            # No interval is extrapolated after the last tick.
            continuous_cm = 0.0
            for coasting, a, b in zip(coast_states[key], rows, rows[1:]):
                if a[2] is None or b[2] is None or b[2] < a[2]:
                    coast_available = False
                    break
                elapsed_ms = b[2] - a[2]
                total_ms += elapsed_ms
                if coasting:
                    coast_ms += elapsed_ms
                    continuous_cm += math.dist(a[0], b[0])
                    longest_coast_cm = max(longest_coast_cm, continuous_cm)
                else:
                    continuous_cm = 0.0
        points = [(i, p) for i, (_, p, _, _) in enumerate(rows) if p is not None]
        ticks += len(rows)
        reported += len(points)
        tracks_with_fix += bool(points)
        all_pdr_cm += sum(math.dist(a, b) for a, b in zip(odometry, odometry[1:]))
        if points:
            i = points[0][0]
            first_fix_m.append(sum(math.dist(a, b) for a, b in zip(odometry[:i], odometry[1:i + 1])) / 100)
            if rows[0][2] is not None and rows[i][2] is not None:
                first_fix_s.append((rows[i][2] - rows[0][2]) / 1000)
        # Reappearing counts as a jump from the last reported point. Attribute to the
        # landing tick; a reporting gap alone does not establish loss/recovery.
        for (i, a), (j, b) in zip(points, points[1:]):
            distance = math.dist(a, b)
            if distance > 300:
                jumps[rows[j][3]] += 1
                gap_jumps += j > i + 1
            fused_cm += distance
            paired_pdr_cm += sum(math.dist(odometry[k], odometry[k + 1]) for k in range(i, j))
    heading_spread.sort()
    return {"jumps_gt_3m": sum(jumps.values()), "jump_reasons": dict(jumps),
            "visual": visual_stats(tracks, references or {}, door_tracks, door_session),
            "jump_reasons_available": has_jump_reasons, "jumps_after_reporting_gap": gap_jumps,
            "median_heading_spread_deg": statistics.median(heading_spread) if heading_spread else None,
            "p90_heading_spread_deg": heading_spread[round(0.9 * (len(heading_spread) - 1))] if heading_spread else None,
            "heading_spread_samples": len(heading_spread),
            "wall_hits": wall_hits if wall_trials else None, "wall_trials": wall_trials if wall_trials else None,
            "stall_count": stalls,
            "stall_classes": [
                {"obstacle": o, "approach": a, "slide_attempted": s, "lateral_attempted": l,
                 "below_global_retry_gate": g, "coast": c, "count": n}
                for (o, a, s, l, g, c), n in sorted(classes.items())
            ] if has_wall_motion and stalls is not None else None,
            "coast_time_share": round(coast_ms / total_ms, 4) if coast_available and total_ms else None,
            "longest_coast_m": round(longest_coast_cm / 100, 2) if coast_available else None,
            "fused_m": round(fused_cm / 100, 2),
            "pdr_matched_m": round(paired_pdr_cm / 100, 2), "pdr_all_m": round(all_pdr_cm / 100, 2),
            "fused_pdr_ratio": round(fused_cm / paired_pdr_cm, 3) if paired_pdr_cm else None,
            "report_share": round(reported / ticks, 3), "tracks_with_fix": tracks_with_fix,
            "median_first_fix_s": round(statistics.median(first_fix_s), 2) if first_fix_s else None,
            "median_first_fix_m": round(statistics.median(first_fix_m), 2) if first_fix_m else None}


def source_tree(commit, repo, dst, env):
    # Only tracked package files; no branch changes, raw data or build state copied from the repo.
    archive_bytes = subprocess.check_output(
        ["git", "archive", "--format=zip", commit, "ios/HPASSKit"],
        cwd=repo, env=env, stderr=subprocess.DEVNULL)
    with zipfile.ZipFile(io.BytesIO(archive_bytes)) as archive:
        archive.extractall(dst)
    return dst / "ios/HPASSKit"


def markdown(result):
    lines = ["", HEADING, "",
             f'{result["dev_survey"]} dev surveys; {result["dev_live"]} dev live sessions.']
    if "runs_per_session" not in result:
        return "\n".join(lines)
    lines.append(f'{result["runs_per_session"]} runs per session and revision. Visual truth is used only for post-replay scoring.')
    groups = [("", "")]
    if result.get("extra_live"):
        groups.append(("extra_", f'Extra live sessions outside office-v1 ({result["extra_live"]}), same map:'))
    for prefix, title in groups:
        lines.extend([""] + ([title, ""] if title else []) + [
            "| Revision | Jumps > 3 m | Estimated path / matched PDR path | Reporting share | Median first fix (s / m) |",
            "|---|---:|---:|---:|---:|"])
        for name in ("baseline", "candidate"):
            m = result[prefix + name]
            revision = "worktree @ " if name == "candidate" and result.get("candidate_worktree") else ""
            ratio = m["fused_pdr_ratio"]
            path_ratio = "n/a" if ratio is None else f"{ratio:.3f}×"
            ttff = " / ".join("n/a" if m[k] is None else f"{m[k]:.2f}"
                              for k in ("median_first_fix_s", "median_first_fix_m"))
            lines.append(f'| {name.title()} ({revision}`{result[name + "_commit"][:12]}`) | {m["jumps_gt_3m"]} | '
                         f'{path_ratio} | {m["report_share"]:.1%} | {ttff} |')
        lines.extend(["", "| Revision | Visual median error (m) | Visual P90 (m) | Scored / truth-aligned ticks | Visual sessions |",
                      "|---|---:|---:|---:|---:|"])
        for name in ("baseline", "candidate"):
            v = result[prefix + name]["visual"]
            median = "n/a" if v["median_m"] is None else f'{v["median_m"]:.2f}'
            p90 = "n/a" if v["p90_m"] is None else f'{v["p90_m"]:.2f}'
            lines.append(f'| {name.title()} | {median} | {p90} | {v["scored"]} / {v["eligible"]} | {v["sessions"]} |')
        door = [result[prefix + name]["visual"]["door_regression"] for name in ("baseline", "candidate")]
        if any(door):
            lines.extend(["", "Door-entry regression (visual-confirmed moving plateaus; synthetic seeds are not independent walks):",
                          "", "| Revision | Confirmed stalls | Runs with a stall / runs | Reported / truth-aligned ticks |",
                          "|---|---:|---:|---:|"])
            for name, v in zip(("baseline", "candidate"), door):
                if v is not None:
                    lines.append(f'| {name.title()} | {v["stalls"]} | {v["runs_with_stall"]} / {v["runs"]} | '
                                 f'{v["reported_ticks"]} / {v["matched_ticks"]} |')
        lines.extend(["", "| Revision | Replay jump reasons (> 3 m) | Of those, after a reporting gap |",
                      "|---|---|---:|"])
        for name in ("baseline", "candidate"):
            m = result[prefix + name]
            if m["jump_reasons_available"]:
                reasons = ", ".join(f"`{reason}`: {count}" for reason, count in sorted(m["jump_reasons"].items()))
            else:
                reasons = f'unavailable (older evaluator): {m["jumps_gt_3m"]}'
            lines.append(f'| {name.title()} | {reasons or "none"} | {m["jumps_after_reporting_gap"]} |')
        if pair := result.get(prefix + "paired_jump_windows"):
            c = pair["counts"]
            lines.extend(["", "Paired >3 m jumps (same session, seed and exact report window; not causal attribution):"])
            lines.append(f'- Both jump: {c.get("both_jump_on_same_report_window", 0)}.')
            for name in ("baseline", "candidate"):
                lines.append(f'- {name.title()} only on the same reported window: '
                             f'{c.get(name + "_only_on_same_report_window", 0)}; '
                             f'overlapping jump on a different window: {c.get(name + "_overlapping_jump_window", 0)}; '
                             f'unmatched: {c.get(name + "_unmatched_window", 0)}.')
            lines.append(f'- Compared tracks: {c.get("valid_tracks", 0)}; '
                         f'excluded invalid tracks: {c.get("invalid_timing_or_position_tracks", 0)}.')
            for t in pair["reason_transitions"]:
                endpoints = "both endpoints within 0.5 m" if t["endpoints_within_0_5m"] else "different endpoints"
                lines.append(f'- Same-window reason: `{t["baseline"]}` → `{t["candidate"]}`: '
                             f'{t["count"]} ({endpoints}).')
        lines.extend(["", "| Revision | Particle heading spread p50 / p90 (°) | Wall / boundary hits per particle proposal |",
                      "|---|---:|---:|"])
        for name in ("baseline", "candidate"):
            m = result[prefix + name]
            spread = m["median_heading_spread_deg"]
            heading = "unavailable" if spread is None else (
                f'{spread:.1f} / {m["p90_heading_spread_deg"]:.1f} (n={m["heading_spread_samples"]})')
            hits, trials = m["wall_hits"], m["wall_trials"]
            wall = "unavailable" if trials is None else f"{hits:,} / {trials:,} ({hits / trials:.1%})"
            lines.append(f"| {name.title()} | {heading} | {wall} |")
        lines.extend(["", "| Revision | Replay stalls (≥1 m PDR, <0.3 m estimate path) |",
                      "|---|---:|"])
        for name in ("baseline", "candidate"):
            count = result[prefix + name].get("stall_count")
            lines.append(f'| {name.title()} | {"unavailable" if count is None else count} |')
        lines.extend(["", "| Revision | Obstacle | Approach | Tangent tried | Lateral tried | Below 90% global gate | Phase | Stalls |",
                      "|---|---|---|---|---|---|---|---:|"])
        for name in ("baseline", "candidate"):
            groups_of_stalls = result[prefix + name].get("stall_classes")
            if not groups_of_stalls:
                count = "unavailable" if groups_of_stalls is None else "0"
                lines.append(f"| {name.title()} | — | — | — | — | — | — | {count} |")
            else:
                for group in groups_of_stalls:
                    fields = ["obstacle", "approach", "slide_attempted", "lateral_attempted",
                              "below_global_retry_gate", "coast", "count"]
                    lines.append("| " + " | ".join([name.title()] + [str(group[k]) for k in fields]) + " |")
        lines.extend(["", "| Revision | Replay time coasting | Longest coast (PDR m) |", "|---|---:|---:|"])
        for name in ("baseline", "candidate"):
            m = result[prefix + name]
            share, distance = m.get("coast_time_share"), m.get("longest_coast_m")
            share_text = "unavailable" if share is None else f"{share:.1%}"
            distance_text = "unavailable" if distance is None else f"{distance:.2f}"
            lines.append(f"| {name.title()} | {share_text} | {distance_text} |")
    if missing := result.get("extra_live_missing"):
        lines.append(f"\nExtra live cohort incomplete: {missing} configured sessions unavailable.")
    if result.get("door_regression_missing"):
        lines.append("\nNo uniquely eligible targeted door fixture from the complete configured inputs; regression not verified.")
    if paired := result.get("paired_door_regression"):
        lines.append(f'\nPaired door fixture: {paired["reproduced"]} baseline moving plateaus; '
                     f'{paired["cleared"]} cleared, {paired["unresolved"]} unresolved, '
                     f'{paired["unobserved"]} unobserved in the paired candidate windows.')
        if states := paired.get("window_states"):
            lines.append("Candidate recovery states per reproduced window (nonexclusive; no raw trace): "
                         + ", ".join(f"`{status}`: {count}" for status, count in sorted(states.items())) + ".")
        if not paired["reproduced"]:
            lines.append("Door fixture verdict: inconclusive; no visual-confirmed baseline plateau was reproduced.")
        elif paired["unresolved"] or paired["unobserved"]:
            lines.append("Door fixture verdict: not verified; at least one reproduced window did not demonstrate recovery.")
        else:
            lines.append("Door fixture verdict: all reproduced visual-confirmed plateau windows cleared.")
    if "labeled_entry" in result:
        entry = result["labeled_entry"]
        if not entry or not entry["entries"]:
            lines.append("\nLabeled room-entry scoring unavailable: no unambiguous room transition in aligned truth.")
        else:
            lines.append(f'\nLabeled room entry: {entry["entries"]} visual transitions; '
                         'success requires a same-room report within 2 m, by three seconds, without a >3 m jump.')
            for label in ("baseline", "candidate"):
                counts = entry[label]
                lines.append(f'- {label.title()}: {counts["matched"]}/{counts["eligible"]} matched; '
                             f'{counts["observed"]}/{counts["eligible"]} had observable reports.')
                a = counts["approach"]
                median = "n/a" if a["median_m"] is None else f'{a["median_m"]:.2f} m'
                lines.append(f'  Last aligned pre-entry error: {median} median '
                             f'({a["scored"]}/{counts["eligible"]} recent); '
                             f'{a["within_1_5m"]} within 1.5 m, {a["over_3_5m"]} over 3.5 m; '
                             f'{a["ever_within_2m"]}/{a["prior_observed"]} ever within 2 m before entry.')
    for label, key in (("Office-v1", "recorded_ui"), ("Extra live", "extra_recorded_ui")):
        if (m := result.get(key)) is not None:
            lines.append(f'\n{label} recorded UI (not replay): {m["sessions"]} logs, '
                         f'{m["shown_share"]:.1%} visible, {m["converged_share"]:.1%} converged, '
                         f'{m["jumps_gt_3m"]} jumps > 3 m.')
    return "\n".join(lines)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", default="origin/main", help="Pin the pre-change commit for comparisons.")
    candidate = parser.add_mutually_exclusive_group()
    candidate.add_argument("--candidate", default="HEAD")
    candidate.add_argument("--candidate-worktree", action="store_true",
                           help="Build the uncommitted HPASSKit checkout without creating a commit.")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--format", choices=("json", "markdown"), default="json",
                        help="Markdown reports missing credentials or HTTP 401/403 as a successful skip.")
    parser.add_argument("--extra-live", default="",
                        help="File listing extra live session names (one per line, # comments) replayed and reported separately.")
    parser.add_argument("--prepare-only", action="store_true", help="Check access to every dev input without compiling Swift.")
    args = parser.parse_args(argv)
    if args.runs <= 0:
        parser.error("--runs must be positive.")
    swift = shutil.which("swift")
    if not swift and not args.prepare_only:
        parser.exit(2, "Swift not found; use a Swift-equipped macOS/Linux host.\n")
    # A user may have TMPDIR inside the checkout; explicitly reject that for private data.
    repo = Path(__file__).resolve().parents[2]
    if Path(tempfile.gettempdir()).resolve().is_relative_to(repo):
        parser.exit(2, "The system temp directory must be outside the repository.\n")
    with tempfile.TemporaryDirectory(prefix="hpass-office-wall-") as tmp:
        root = Path(tmp)
        try:
            extra_names = []
            if args.extra_live:
                for line in Path(args.extra_live).read_text(encoding="utf-8").splitlines():
                    line = line.split("#", 1)[0].strip()
                    if line:
                        extra_names.append(line)
            map_path, survey, live, extra, map_id = download_dev(root, extra_names)
        except DatasetAccessDenied:
            if args.format != "markdown":
                raise
            print(f"\n{HEADING}\n\nskipped: no access")
            return
        result = {"dataset": "office-v1", "dev_survey": len(survey), "dev_live": len(live), "extra_live": len(extra)}
        if not args.prepare_only:
            result["recorded_ui"] = published_ui_summary(live)
            if extra:
                result["extra_recorded_ui"] = published_ui_summary(extra)
            env = {k: v for k, v in os.environ.items() if k not in PRIVATE_ENV}
            env["SWIFT_DETERMINISTIC_HASHING"] = "1"
            result["runs_per_session"] = args.runs
            if args.candidate_worktree:
                result["candidate_worktree"] = True
            reviews = {session: visual_reference(session) for session in live + extra}
            polygon = door_entry_polygon(map_path)
            fixture, _, _ = select_door_fixture(live, extra, reviews, polygon, map_id)
            if len(extra) != len(extra_names):
                result["extra_live_missing"] = len(extra_names) - len(extra)
                fixture = None
            result["door_regression_missing"] = fixture is None
            visual = {session.name: review for session, review in reviews.items()}
            jump_tracks = {}
            door_tracks = {"baseline": {}, "candidate": {}}
            candidate_door_diagnostics = {}
            for name, ref in (("baseline", args.baseline), ("candidate", args.candidate)):
                # Archive exact revisions unless explicitly re-evaluating uncommitted code.
                use_worktree = name == "candidate" and args.candidate_worktree
                try:
                    commit = subprocess.check_output(
                        ["git", "rev-parse", "--verify", "--end-of-options", ref + "^{commit}"],
                        cwd=repo, env=env, stderr=subprocess.DEVNULL, text=True).strip()
                    package = repo / "ios/HPASSKit" if use_worktree else source_tree(commit, repo, root / name, env)
                except subprocess.CalledProcessError:
                    raise ReplayError(f"Could not archive the {name} HPASSKit revision.") from None
                result[name + "_commit"] = commit
                for prefix, tests in (("", live), ("extra_", extra)):
                    if not tests:
                        continue
                    track = root / (prefix + name + ".csv")
                    scratch = ["--scratch-path", str(root / "worktree-build")] if use_worktree else []
                    with (root / (prefix + name + ".log")).open("w", encoding="utf-8") as log:
                        process = subprocess.run([swift, "run", "-c", "release", "--package-path", str(package), *scratch,
                            "hpass-eval", "--map", str(map_path), "--build", ",".join(map(str, survey)),
                            "--test", ",".join(map(str, tests)), "--map-build", "production", "--motion", "pdr-imu",
                            "--no-reference", "--no-ble", "--rooms", "--carry-motion", "--runs", str(args.runs),
                            "--odo-out", str(track)], env=env, stdout=log, stderr=subprocess.STDOUT)
                        if process.returncode:
                            raise ReplayError(f"{name} hpass-eval failed (exit {process.returncode}).")
                    trace = jump_tracks[prefix, name] = {}
                    result[prefix + name] = aggregate(
                        track, {(p.name, run) for p in tests for run in range(1, args.runs + 1)}, visual, door_tracks[name],
                        candidate_door_diagnostics if name == "candidate" else None,
                        door_session=fixture.name if fixture else None, jump_tracks=trace)
            for prefix in ("", "extra_"):
                if (prefix, "baseline") in jump_tracks:
                    result[prefix + "paired_jump_windows"] = paired_jump_windows(
                        jump_tracks[prefix, "baseline"], jump_tracks[prefix, "candidate"])
            if fixture is not None:
                result["paired_door_regression"] = paired_door_regression(
                    door_tracks["baseline"], door_tracks["candidate"], reviews[fixture],
                    candidate_door_diagnostics)
                result["labeled_entry"] = labeled_entry_regression(
                    door_tracks["baseline"], door_tracks["candidate"], reviews[fixture], polygon)
        print(markdown(result) if args.format == "markdown" else json.dumps(result, indent=2))


if __name__ == "__main__":
    try:
        main()
    except ReplayError as error:
        raise SystemExit(str(error)) from None
    except Exception as error:  # Deliberately suppress raw request, archive and session diagnostics.
        raise SystemExit(f"Office replay failed ({type(error).__name__}).") from None
