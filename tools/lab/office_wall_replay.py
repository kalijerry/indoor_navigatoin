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
            # Keep the established dev cohort measurable. No retries or broader
            # credentials; a partial extra cohort cannot identify a unique fixture.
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


def visual_alignment(ref, times, time):
    """The existing alignment rule plus a fixed diagnostic coverage label."""
    if time is None:
        return None, "missing_timestamp"
    if not times:
        return None, "no_reference"
    i = bisect_left(times, time)
    if i < len(times) and times[i] == time:
        return ref[i][1], "aligned"
    if i == 0:
        return None, "before_reference"
    if i == len(times):
        return None, "after_reference"
    if times[i] - times[i - 1] > 500:
        return None, "internal_gap"
    fraction = (time - times[i - 1]) / (times[i] - times[i - 1])
    point = tuple(a + fraction * (b - a) for a, b in zip(ref[i - 1][1], ref[i][1]))
    return point, "aligned"


def visual_point(ref, times, time):
    return visual_alignment(ref, times, time)[0]


def moving_plateaus(rows, truth):
    for window in stall_windows(rows) or ():
        start, end = window.start - 1, window.stop - 1
        if all(p is not None for p in truth[start:end + 1]) and math.dist(truth[start], truth[end]) >= 100:
            yield start, end


def visual_stats(tracks, references, door_tracks=None, *, fixture_name=None):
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
        if session == fixture_name:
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


def first_room_crossing(segment, polygon):
    """First pair of reported points transitioning into the room, in input order."""
    for (previous_t, previous), (time, point) in zip(segment, segment[1:]):
        if not point_in_polygon(previous, polygon) and point_in_polygon(point, polygon):
            return previous_t, previous, time, point
    return None


def crossing_rejection(crossing, reference, times, polygon, entry):
    """Mutually exclusive checks, never an inference about filter internals."""
    previous_t, previous, time, point = crossing
    if time < entry:
        return "before_visual_entry"
    if not 0 < time - previous_t <= 500:
        return "reporting_gap"
    if not math.dist(previous, point) <= 300:
        return "jump_over_3m"
    truth = visual_point(reference, times, time)
    if truth is None:
        return "truth_gap"
    if not point_in_polygon(truth, polygon):
        return "truth_outside_room"
    if not math.dist(point, truth) <= 200:
        return "error_over_2m"
    return "matched"


def strict_room_crossing(rows, reference, times, polygon, entry, lookahead=False, on_reporting_gap=None):
    """Return the unchanged acceptance outcome, observability, and one symptom."""
    start, deadline = entry - 1000, entry + 3000
    segment = [(t, point) for _, point, t, _ in rows
               if t is not None and start <= t <= deadline and point is not None]
    if not any(t < entry for t, _ in segment):
        return False, "no_pre_entry_report"
    observed = any(t >= entry and (truth := visual_point(reference, times, t)) is not None
                   and point_in_polygon(truth, polygon) for t, _ in segment)
    if point_in_polygon(segment[0][1], polygon):
        return observed, "first_report_already_inside"
    if pair := first_room_crossing(segment, polygon):
        outcome = crossing_rejection(pair, reference, times, polygon, entry)
        if outcome == "reporting_gap" and on_reporting_gap is not None:
            on_reporting_gap(pair[0], pair[2])
        return observed, outcome
    if not observed:
        return False, "no_aligned_post_entry_report"
    # The full natural replay may run past the acceptance deadline. Inspect
    # only a continuously truth-observed continuation of this same visit.
    # Never extend/re-run the cropped experiment to obtain this symptom.
    if lookahead:
        previous_t = entry
        visit_end = deadline
        for t, truth in reference[bisect_left(times, entry) + 1:]:
            if t > entry + 6000 or t - previous_t > 500 or not point_in_polygon(truth, polygon):
                break
            visit_end = t
            previous_t = t
        later = [(t, point) for _, point, t, _ in rows
                 if t is not None and deadline < t <= visit_end and point is not None]
        if (pair := first_room_crossing(segment[-1:] + later, polygon)) is not None:
            if crossing_rejection(pair, reference, times, polygon, entry) == "matched":
                return observed, "late_aligned_crossing"
    continuous = (deadline - segment[-1][0] <= 500
                  and all(0 < t - previous_t <= 500 for (previous_t, _), (t, _) in zip(segment, segment[1:])))
    return observed, "no_crossing_continuously_outside" if continuous else "no_crossing_sparse_reports"


def labeled_entry_regression(baseline, candidate, reference, polygon, entries=None, lookahead=True,
                             on_reporting_gap=None):
    """Compare entry against map-aligned truth. Only counts, never times, leave CI."""
    if polygon is None:
        return None
    times = [t for t, _ in reference]
    if entries is None:
        entries = labeled_entry_times(reference, polygon)
    if not entries:
        return {"entries": 0}
    result = {"entries": len(entries)}
    for label, tracks in (("baseline", baseline), ("candidate", candidate)):
        matched = observed = ever_near = prior_observed = 0
        approach_errors = []
        outcomes = Counter()
        for key, rows in tracks.items():
            def record_gap(start, end):
                on_reporting_gap(key, start, end)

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
                is_observed, outcome = strict_room_crossing(rows, reference, times, polygon, entry, lookahead,
                                                            record_gap if on_reporting_gap is not None else None)
                observed += is_observed
                matched += outcome == "matched"
                outcomes[outcome] += 1
        result[label] = {"matched": matched, "observed": observed, "eligible": len(entries) * len(tracks),
                         "crossing_outcomes": dict(sorted(outcomes.items())),
                         "approach": {
                             "scored": len(approach_errors),
                             "median_m": statistics.median(approach_errors) if approach_errors else None,
                             "within_1_5m": sum(error <= 1.5 for error in approach_errors),
                             "over_3_5m": sum(error > 3.5 for error in approach_errors),
                             "ever_within_2m": ever_near, "prior_observed": prior_observed,
                         }}
    return result


def prepare_entry_control(session, reference, polygon, target):
    """Reuse Lab's sanitized sensor crop; unseeded replay ignores its truth sidecar."""
    from cold_start_replay import Reference, Session, Trial, imu_range, reference_segments, write_trial

    entries = labeled_entry_times(reference, polygon)
    if not entries:
        return 0, {}
    imu_start, imu_end = imu_range(session)
    segments = tuple(reference_segments((t, *point) for t, point in reference))
    source = Session("control", "office", session, segments, imu_start, imu_end)
    windows = {}
    for index, entry in enumerate(entries, 1):
        start, end = entry - 6000, entry + 3000
        if start < imu_start or end > imu_end:
            continue
        segment = next((part for part in segments if part.times[0] <= start and end <= part.times[-1]), None)
        if segment is None or point_in_polygon(segment.at(start)[0], polygon):
            continue
        name = f"trial-{index}"
        # The known-start evaluator only emits ticks with a reference not older
        # than 300 ms; add interpolated points inside the already contiguous
        # span so that it does not drop more ticks than the unseeded arm.
        dense_times = sorted({start, end, *range(start, end, 200),
                              *(t for t in segment.times if start < t < end)})
        dense = Reference([(t, *segment.at(t)[0]) for t in dense_times])
        trial = Trial(name, source, dense, "tracking", start, end)
        write_trial(trial, target / name)
        windows[name] = (entry, trial.offset)
    return len(entries), windows


CADENCE_FIELDS = ("session", "run", "t_ms", "published", "reference_available", "estimate_present")


CADENCE_ROOM_FIELDS = ("room_top_mass", "room_second_mass", "shared_door_near")
CADENCE_SEAM_FIELDS = ("shared_open_seam",)
ROOM_PAIR_EXPLORATORY_MASS = 0.85


def cadence_room_state(row):
    """Optional telemetry failures cannot erase otherwise valid cadence data."""
    try:
        top, second = (float(row[name]) if row[name] != "" else None for name in CADENCE_ROOM_FIELDS[:2])
        door = row["shared_door_near"]
        seam = row.get("shared_open_seam", "")
        if (any(m is not None and (not math.isfinite(m) or not 0 <= m <= 1) for m in (top, second))
                or (second is not None and (top is None or second > top or math.fsum((top, second)) > 1 + 1e-9))
                or any(field not in {"", "0", "1"} for field in (door, seam))
                or ((door or seam) and (second is None or second <= 0))):
            return None
        return top, second, (door == "1" if door else None), (seam == "1" if seam else None)
    except (TypeError, ValueError):
        return None


def load_entry_cadence(path, windows, seeds):
    tracks, room_states = {}, {}
    with path.open(encoding="utf-8", newline="") as stream:
        reader = csv.DictReader(stream)
        fields = tuple(reader.fieldnames or ())
        if fields not in {CADENCE_FIELDS, CADENCE_FIELDS + CADENCE_ROOM_FIELDS,
                          CADENCE_FIELDS + CADENCE_ROOM_FIELDS + CADENCE_SEAM_FIELDS}:
            raise ReplayError("Invalid entry-cadence columns.")
        has_room_fields = len(fields) > len(CADENCE_FIELDS)
        for row in reader:
            key = row["session"], int(row["run"])
            if key[0] not in windows or not 1 <= key[1] <= seeds:
                raise ReplayError("Unmatched entry-cadence track.")
            stamp = int(row["t_ms"]) - windows[key[0]][1]
            flags = tuple(row[field] for field in CADENCE_FIELDS[3:])
            if any(flag not in {"0", "1"} for flag in flags) or (flags[0] == "1" and flags[2] == "0"):
                raise ReplayError("Invalid entry-cadence state.")
            tracks.setdefault(key, {}).setdefault(stamp, []).append(tuple(flag == "1" for flag in flags))
            if has_room_fields:
                room_states.setdefault(key, {})[stamp] = cadence_room_state(row)
    return tracks, room_states if has_room_fields else None


def crop_input_times(fixtures, name, offset):
    with (fixtures / name / "imu.csv").open(encoding="utf-8-sig", newline="") as stream:
        rows = csv.reader(stream)
        header = next(rows, [])
        if not header or header[0] != "t_ms":
            raise ReplayError("Invalid entry-control IMU columns.")
        return [int(row[0]) - offset for row in rows if row]


def entry_cadence_summary(path, fixtures, windows, seeds, gaps, track_flags, reference=()):
    """Only examine ticks strictly between the exact rejected crossing reports."""
    summary = {"reporting_gaps": len(gaps), "diagnosed_gaps": 0, "gap_kinds": {}, "interior_ticks": {}, "unpublished_convergence": {}}
    try:
        cadence, room_states = load_entry_cadence(path, windows, seeds)
    except FileNotFoundError:
        return {**summary, "unavailable": "no cadence CSV"}
    except (OSError, TypeError, ValueError, KeyError, ReplayError, csv.Error):
        return {**summary, "unavailable": "invalid cadence CSV"}
    if not cadence:
        return {**summary, "unavailable": "empty cadence CSV"}
    counts, tick_counts, convergence, posterior = Counter(), Counter(), Counter(), Counter()
    ref_times = [t for t, _ in reference]
    # Tick states are mutually exclusive except the explicit additionally
    # missing-reference count, which annotates unpublished/absent estimates.
    input_times = {}
    for key, (start, end) in gaps.items():
        if end <= start:
            counts["duplicate_report_time" if end == start else "non_forward_report_time"] += 1
            continue
        cadence_track, ordinary_track = cadence.get(key, {}), track_flags[key]
        endpoint_state = [(True, True, True)]
        # An absent reported endpoint invalidates coverage claims for this gap.
        if any(cadence_track.get(t) != endpoint_state for t in (start, end)):
            counts["missing_or_ambiguous_endpoints"] += 1
            continue
        between = {t: flags for t, flags in cadence_track.items() if start < t < end}
        ordinary = {t: states for t, states in ordinary_track.items() if start < t < end}
        if (any(len(flags) != 1 for flags in between.values())
                or any(len(states) != 1 for states in ordinary.values())
                or not ordinary.keys() <= between.keys()
                or any((ordinary[t][0][0] if t in ordinary else None)
                       != (str(int(flags[0][0])) if flags[0][1] else None)
                       for t, flags in between.items())
                or any(flags[0][0] and flags[0][1] for flags in between.values())):
            counts["track_cadence_disagree"] += 1
            continue
        if between:
            counts["intermediate_fusion_ticks"] += 1
            for t, [(published, ref_available, estimate_present)] in between.items():
                if published:
                    tick_counts["published_but_reference_gated"] += 1
                else:
                    tick_counts["unpublished_estimate" if estimate_present else "no_estimate"] += 1
                    if not ref_available:
                        tick_counts["also_missing_reference"] += 1
                    if estimate_present:
                        # In this evaluator, published = converged && !roomOnly.
                        # Only a joined, finite estimate with a valid convergence
                        # flag can identify the converged-but-room-only case.
                        state = "convergence_state_unknown"
                        if ref_available:
                            _, converged, estimate = ordinary[t][0]
                            if estimate is not None and converged in {"0", "1"}:
                                state = "room_only" if converged == "1" else "unconverged"
                        convergence[state] += 1
                        if state == "room_only" and room_states is not None:
                            posterior["room_only_ticks"] += 1
                            room_state = room_states.get(key, {}).get(t)
                            if room_state is None:
                                posterior["invalid_room_fields"] += 1
                                top = second = near_door = open_seam = None
                            else:
                                top, second, near_door, open_seam = room_state
                            paired = top is not None and second is not None and second > 0
                            enough = paired and math.fsum((top, second)) + 1e-9 >= ROOM_PAIR_EXPLORATORY_MASS
                            posterior["pair_present" if paired else "pair_unavailable"] += 1
                            if paired:
                                posterior["pair_mass_ge_85pct" if enough else "pair_mass_below_85pct"] += 1
                            door_key = {True: "shared_door_near", False: "shared_door_not_near",
                                        None: "shared_door_unknown"}[near_door]
                            posterior[door_key] += 1
                            seam_key = {True: "shared_open_seam", False: "no_shared_open_seam",
                                        None: "shared_open_seam_unknown"}[open_seam]
                            posterior[seam_key] += 1
                            both = enough and near_door is True
                            if both:
                                posterior["pair_mass_and_near_door"] += 1
                            actual = visual_point(reference, ref_times, t)
                            if actual is not None:
                                posterior["visual_aligned"] += 1
                                within = math.dist(estimate, actual) <= 200
                                posterior["visual_within_2m"] += within
                                if both:
                                    posterior["pair_mass_and_near_door_visual_aligned"] += 1
                                    posterior["pair_mass_and_near_door_visual_within_2m"] += within
        else:
            name = key[0]
            if name not in input_times:
                try:
                    input_times[name] = (crop_input_times(fixtures, name, windows[name][1])
                                         if fixtures is not None else None)
                except (OSError, ValueError, ReplayError, csv.Error):
                    input_times[name] = None
            imu = input_times[name]
            if not imu or min(imu) > start or max(imu) < end:
                counts["no_fusion_ticks_imu_unknown"] += 1
            elif any(start < t < end for t in imu):
                counts["no_fusion_ticks_despite_imu_csv_rows"] += 1
            else:
                counts["no_intermediate_imu_csv_rows"] += 1
    unknown = counts["missing_or_ambiguous_endpoints"] + counts["track_cadence_disagree"]
    result = {**summary, "diagnosed_gaps": sum(counts.values()) - unknown,
            "gap_kinds": {name: count for name, count in sorted(counts.items()) if count},
            "interior_ticks": dict(sorted(tick_counts.items())),
            "unpublished_convergence": dict(sorted(convergence.items()))}
    if room_states is not None:
        result["room_only_posterior"] = dict(sorted(posterior.items()))
    return result


def score_entry_control(track, windows, reference, polygon, seeds, seeded, cadence=None, fixtures=None):
    tracks, track_flags, gaps, proxy_tracks = {}, {}, {}, {}
    with track.open(encoding="utf-8", newline="") as stream:
        for row in csv.DictReader(stream):
            key = row["session"], int(row["run"])
            if key[0] not in windows or not 1 <= key[1] <= seeds:
                raise ReplayError("Unmatched entry-control track.")
            if not seeded and (row["ref_x"] or row["ref_y"]):
                raise ReplayError("Unexpected reference data in unseeded entry control.")
            t = int(row["t_ms"]) - windows[key[0]][1]
            if cadence is not None:
                try:
                    estimate = tuple(float(row.get(field)) for field in ("est_x", "est_y"))
                    if not all(map(math.isfinite, estimate)):
                        estimate = None
                except (TypeError, ValueError):
                    estimate = None
                converged = row.get("converged")
                track_flags.setdefault(key, {}).setdefault(t, []).append((row["published"], converged, estimate))
                # The app-dot proxy intentionally includes converged room-only
                # rows. It is not a phone trace and never supplies acceptance.
                proxy_tracks.setdefault(key, []).append((None, estimate if converged == "1" else None, t, ""))
            point = None
            if row["published"] == "1" and row["est_x"] and row["est_y"]:
                xy = float(row["est_x"]), float(row["est_y"])
                if all(map(math.isfinite, xy)):
                    point = xy
            tracks.setdefault(key, []).append((None, point, t, ""))
    result = {"matched": 0, "observed": 0, "eligible": len(windows) * seeds,
              "output_tracks": len(tracks), "recent_aligned": 0, "recent_within_2m": 0}
    times = [t for t, _ in reference]
    outcomes, proxy_outcomes = Counter(), Counter()
    if missing := result["eligible"] - result["output_tracks"]:
        proxy_outcomes["no_output_track"] = missing
        outcomes["no_output_track"] = missing
    proxy_observed = 0
    for name, (entry, _) in windows.items():
        if cadence is not None:
            for key, rows in proxy_tracks.items():
                if key[0] == name:
                    observed, outcome = strict_room_crossing(sorted(rows, key=lambda row: row[2]),
                                                             reference, times, polygon, entry)
                    proxy_outcomes[outcome] += 1
                    proxy_observed += observed
        group = {key: sorted(rows, key=lambda row: row[2]) for key, rows in tracks.items() if key[0] == name}
        def collect_gap(key, start, end):
            gaps[key] = (start, end)

        counts = labeled_entry_regression(group, {}, reference, polygon, entries=[entry], lookahead=False,
                                          on_reporting_gap=collect_gap if cadence is not None else None)["baseline"]
        outcomes.update(counts["crossing_outcomes"])
        for key in ("matched", "observed"):
            result[key] += counts[key]
        for rows in group.values():
            for _, point, t, _ in reversed(rows):
                if t >= entry or point is None:
                    continue
                if t < entry - 1000:
                    break
                if (truth := visual_point(reference, times, t)) is not None:
                    result["recent_aligned"] += 1
                    result["recent_within_2m"] += int(math.dist(point, truth) <= 200)
                    break
    result["crossing_outcomes"] = dict(sorted(outcomes.items()))
    if cadence is not None:
        result["cadence"] = entry_cadence_summary(cadence, fixtures, windows, seeds, gaps, track_flags, reference)
        if "room_only_posterior" in result["cadence"]:
            result["converged_dot_proxy"] = {
                "eligible": result["eligible"], "matched": proxy_outcomes.get("matched", 0),
                "observed": proxy_observed, "crossing_outcomes": dict(sorted(proxy_outcomes.items())),
            }
    if not tracks:
        result["unavailable"] = "no evaluator tracks"
    return result


def run_entry_control(swift, package, scratch, root, variant, map_path, survey, fixtures,
                      windows, reference, polygon, seeds, env, cadence_diagnostics=False):
    result = {}
    for label, flags in (
        ("unseeded", ["--no-reference"]),
        ("known-start", ["--oracle-start", "--start-heading", "unknown", "--no-tracking-calibration"]),
    ):
        track = root / f"entry-control-{variant}-{label}.csv"
        cadence = (root / f"entry-cadence-{variant}-{label}.csv"
                   if cadence_diagnostics and variant == "candidate" and label == "known-start" else None)
        with (root / f"entry-control-{variant}-{label}.log").open("w", encoding="utf-8") as log:
            command = [swift, "run", "-c", "release", "--package-path", str(package), *scratch,
                       "hpass-eval", "--map", str(map_path), "--build", ",".join(map(str, survey)),
                       "--test", ",".join(str(fixtures / name) for name in windows),
                       "--map-build", "production", "--motion", "pdr-imu", "--no-ble", "--no-cold-compass",
                       "--rooms", "--carry-motion", "--runs", str(seeds), "--track-out", str(track), *flags]
            args = command + (["--cadence-out", str(cadence)] if cadence is not None else [])
            process = subprocess.run(args, env=env, stdout=log, stderr=subprocess.STDOUT)
            if process.returncode and cadence is not None:
                # Optional diagnostic failure must not suppress the original control arm.
                cadence.unlink(missing_ok=True)
                process = subprocess.run(command, env=env, stdout=log, stderr=subprocess.STDOUT)
        result[label] = ({"unavailable": "evaluator failed"} if process.returncode else
                         score_entry_control(track, windows, reference, polygon, seeds, label == "known-start",
                                             cadence=cadence, fixtures=fixtures))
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


def aggregate(path, expected, references=None, door_tracks=None, door_diagnostics=None, *, fixture_name=None):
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
            if door_diagnostics is not None and key[0] == fixture_name and t:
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
            "visual": visual_stats(tracks, references or {}, door_tracks, fixture_name=fixture_name),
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


def format_crossing_outcomes(counts):
    outcomes = counts.get("crossing_outcomes")
    if not outcomes:
        return None
    return "  Entry scoring outcomes (not causes): " + ", ".join(
        f"`{outcome}`: {count}" for outcome, count in sorted(outcomes.items())) + "."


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
    if missing := result.get("extra_live_unavailable"):
        lines.append(f"\nExtra cohort is partial: {missing} requested recordings unavailable with existing access. "
                     "Do not compare it as the full cohort.")
    if reason := result.get("door_regression_unavailable"):
        lines.append(f"\nTargeted door fixture unavailable ({reason}); regression not verified.")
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
                if outcomes := format_crossing_outcomes(counts):
                    lines.append(outcomes)
    if recorded := result.get("recorded_ui_entry"):
        lines.append('\nRecorded phone blue dot (independent diagnostic; may include assisted fixes; not cold-start acceptance).')
        if not recorded["available"]:
            lines.append(f'- Unavailable: `{recorded["reason"]}`.')
        else:
            if capture := recorded.get("capture_start"):
                lines.append(f'- Recorded phone start setting: `{capture}`; not proof of assistance or lack thereof.')
            lines.append(f'- Visual entries: {recorded["entries"]}; a logged hidden/excluded tick cannot bridge a crossing.')
            for label, counts in recorded["streams"].items():
                lines.append(f'- {label}: {counts["matched"]}/{counts["eligible"]} matched; '
                             f'{counts["observed"]} observable.')
                if outcomes := format_crossing_outcomes(counts):
                    lines.append(outcomes)
            if groups := recorded.get("crop_eligibility"):
                if not groups["available"]:
                    lines.append(f'- Crop cross-tab unavailable: `{groups["reason"]}`.')
                else:
                    for key, label in (("eligible", "Eligible crop"), ("not_eligible", "No eligible crop")):
                        bucket = groups[key]
                        detail = "; ".join(f'{name}: {counts["matched"]} matched, {counts["observed"]} observable'
                                           for name, counts in bucket["streams"].items())
                        lines.append(f'- {label} ({bucket["visual_entries"]} recorded visual entries): {detail}.')
    if control := result.get("entry_control"):
        lines.append('\nKnown-start doorway control (diagnostic only, not acceptance): '
                     'identical cropped IMU inputs, unknown heading, no forced loss or video; '
                     'known-start also selects a distinct tracking profile.')
        lines.append(f'- Eligible crops: {control["crops"]}/{control["visual_entries"]} visual entries; '
                     'cropped output ends at the three-second deadline, so later crossing is unobserved.')
        if control.get("unavailable"):
            lines.append(f'- Unavailable: {control["unavailable"]}.')
        for variant, arms in control.get("variants", {}).items():
            for arm, counts in arms.items():
                if counts.get("unavailable"):
                    denominator = f'; {counts["eligible"]} expected' if "eligible" in counts else ""
                    lines.append(f'- {variant.title()} / {arm}: unavailable ({counts["unavailable"]}{denominator}).')
                else:
                    lines.append(f'- {variant.title()} / {arm}: {counts["matched"]}/{counts["eligible"]} matched; '
                                 f'{counts["observed"]} observable; {counts["output_tracks"]} output tracks; '
                                 f'{counts["recent_within_2m"]}/{counts["recent_aligned"]} '
                                 'last aligned pre-entry reports within 2 m.')
                if outcomes := format_crossing_outcomes(counts):
                    lines.append(outcomes)
                if cadence := counts.get("cadence"):
                    lines.append(f'  Reporting-gap cadence: {cadence["diagnosed_gaps"]}/'
                                 f'{cadence["reporting_gaps"]} classified (pre-reference Fusion outputs only; '
                                 'IMU CSV rows do not prove sensor samples were accepted).')
                    if cadence.get("unavailable"):
                        lines.append(f'  Cadence unavailable: {cadence["unavailable"]}.')
                    for title, column in (("Gap classifications", "gap_kinds"),
                                          ("Intermediate Fusion tick states", "interior_ticks"),
                                          ("Unpublished estimates by convergence", "unpublished_convergence"),
                                          ("Room-only posterior (exploratory; not acceptance)",
                                           "room_only_posterior")):
                        if states := cadence[column]:
                            lines.append(f"  {title}: " + ", ".join(
                                f"`{state}`: {count}" for state, count in states.items()) + ".")
                if proxy := counts.get("converged_dot_proxy"):
                    lines.append(f'  Converged-dot proxy (includes room-only; not phone evidence or acceptance): '
                                 f'{proxy["matched"]}/{proxy["eligible"]} matched; {proxy["observed"]} observable.')
                    if outcomes := format_crossing_outcomes(proxy):
                        lines.append(outcomes)
    if audit := result.get("cold_audit"):
        from office_cold_audit import report_lines

        lines.append('\nCold-start attribution (diagnostic only; no effect on paired replay):')
        for variant, records in audit.items():
            lines.append(f'- {variant.title()}:')
            if not records:
                lines.append('  - Unavailable: no aligned fixture or diagnostic output.')
            else:
                lines.extend(f'  - {line.strip()}' for line in report_lines(records["natural"], records["sidecar"]))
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
    parser.add_argument("--entry-control", action="store_true",
                        help="Report a cropped known-position/unknown-heading doorway diagnostic, including candidate cadence.")
    parser.add_argument("--cold-audit", action="store_true",
                        help="Also report actual cold fixes and up to three bounded passive magnetic probes per revision.")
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
        if len(extra) < len(extra_names):
            result["extra_live_unavailable"] = len(extra_names) - len(extra)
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
            visual = {session.name: reference for session, reference in reviews.items()}
            polygon = door_entry_polygon(map_path)
            if result.get("extra_live_unavailable"):
                fixture, entries, reason = None, (), "extra cohort access incomplete"
            else:
                fixture, entries, reason = select_door_fixture(live, extra, reviews, polygon, map_id)
            if reason:
                result["door_regression_unavailable"] = reason
            fixture_name = fixture.name if fixture is not None else None
            fixture_ref = reviews.get(fixture, ())
            if args.cold_audit:
                from office_cold_audit import natural_report, sidecar_report

                audit = result["cold_audit"] = {"baseline": None, "candidate": None}
            control_windows = {}
            crop_entry_times = None
            if args.entry_control:
                control = result["entry_control"] = {"visual_entries": 0, "crops": 0, "variants": {}}
                control_fixtures = root / "entry-control-fixtures"
                if fixture is not None:
                    try:
                        control["visual_entries"], control_windows = prepare_entry_control(
                            fixture, fixture_ref, polygon, control_fixtures)
                    except (OSError, ValueError, StopIteration):
                        control["unavailable"] = "fixture preparation failed"
                    else:
                        crop_entry_times = tuple(entry for entry, _ in control_windows.values())
                    control["crops"] = len(control_windows)
                if not control_windows and "unavailable" not in control:
                    control["unavailable"] = reason or "no eligible aligned crop"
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
                    swift_prefix = [swift, "run", "-c", "release", "--package-path", str(package), *scratch, "hpass-eval"]
                    capture = []
                    if args.cold_audit and fixture in tests:
                        audit_track = root / f"cold-{name}-track.csv"
                        capture = ["--track-out", str(audit_track)]
                    with (root / (prefix + name + ".log")).open("w", encoding="utf-8") as log:
                        process = subprocess.run([*swift_prefix, "--map", str(map_path), "--build", ",".join(map(str, survey)),
                            "--test", ",".join(map(str, tests)), "--map-build", "production", "--motion", "pdr-imu",
                            "--no-reference", "--no-ble", "--rooms", "--carry-motion", "--runs", str(args.runs),
                            "--odo-out", str(track), *capture], env=env, stdout=log, stderr=subprocess.STDOUT)
                        if process.returncode:
                            raise ReplayError(f"{name} hpass-eval failed (exit {process.returncode}).")
                    result[prefix + name] = aggregate(
                        track, {(p.name, run) for p in tests for run in range(1, args.runs + 1)}, visual, door_tracks[name],
                        candidate_door_diagnostics if name == "candidate" else None, fixture_name=fixture_name)
                    if capture:
                        audit_root = root / f"cold-{name}"
                        audit_root.mkdir()
                        try:
                            natural = natural_report(audit_track, fixture_name, args.runs, fixture_ref, entries)
                        except (OSError, ValueError, KeyError, TypeError, csv.Error):
                            continue  # Diagnostic data must not invalidate the paired report.
                        try:
                            sidecar = sidecar_report(swift_prefix, map_path, survey, fixture, fixture_ref, env,
                                                     audit_root, entries, multi_query=True)
                        except (OSError, ValueError, KeyError, TypeError):
                            sidecar = {"status": "invalid_diagnostic_output"}
                        audit[name] = {"natural": natural, "sidecar": sidecar}
                if control_windows:
                    try:
                        control["variants"][name] = run_entry_control(
                            swift, package, scratch, root, name, map_path, survey, control_fixtures,
                            control_windows, fixture_ref, polygon, args.runs, env,
                            cadence_diagnostics=True)
                    except (OSError, ValueError, KeyError, ReplayError):
                        control["unavailable"] = "one or more control arms emitted invalid tracks"
            if fixture is not None:
                result["paired_door_regression"] = paired_door_regression(
                    door_tracks["baseline"], door_tracks["candidate"], fixture_ref,
                    candidate_door_diagnostics)
                result["labeled_entry"] = labeled_entry_regression(
                    door_tracks["baseline"], door_tracks["candidate"], fixture_ref,
                    polygon)
                if args.entry_control:
                    from office_recorded_ui_entry import recorded_ui_entry

                    result["recorded_ui_entry"] = recorded_ui_entry(
                        fixture, fixture_ref, polygon, entry_times=labeled_entry_times,
                        strict_crossing=strict_room_crossing, first_crossing=first_room_crossing,
                        crop_entry_times=crop_entry_times)
        print(markdown(result) if args.format == "markdown" else json.dumps(result, indent=2))


if __name__ == "__main__":
    try:
        main()
    except ReplayError as error:
        raise SystemExit(str(error)) from None
    except Exception as error:  # Deliberately suppress raw request, archive and session diagnostics.
        raise SystemExit(f"Office replay failed ({type(error).__name__}).") from None
