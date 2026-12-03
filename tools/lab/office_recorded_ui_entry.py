"""Offline-only room-entry diagnostics on the phone's recorded blue dot."""

from collections import Counter
import csv
import json
import math


REQUIRED_COLUMNS = {"t_ms", "x_cm", "y_cm", "converged", "loc_state"}


def _capture_start(path):
    # Do not infer initialization from visual_fixes, the UI track, raw version
    # strings, or a missing purpose field in older recordings.
    try:
        with path.open(encoding="utf-8") as stream:
            meta = json.load(stream)
    except (OSError, ValueError, RecursionError):
        return "unknown"
    if not isinstance(meta, dict) or meta.get("purpose") != "review":
        return "unknown"
    start = meta.get("review_start")
    if start == "auto":
        return "review_magnetic_auto"
    if start == "visual":
        return "review_visual"
    return "unknown"


def _read_streams(path):
    streams = {"visible": [], "tracking_converged": []}
    try:
        with path.open(encoding="utf-8-sig", newline="") as stream:
            reader = csv.DictReader(stream, strict=True)
            if not reader.fieldnames or not REQUIRED_COLUMNS.issubset(reader.fieldnames):
                return None, "invalid_log"
            if len(reader.fieldnames) != len(set(reader.fieldnames)):
                return None, "invalid_log"
            previous = None
            for row in reader:
                stamp = int(row["t_ms"])
                if stamp < 0 or previous is not None and stamp < previous:
                    # Reordering logged UI actions can manufacture a crossing.
                    return None, "invalid_order"
                try:
                    point = float(row["x_cm"]), float(row["y_cm"])
                    if not all(map(math.isfinite, point)) or None in row:
                        point = None
                except (TypeError, ValueError):
                    point = None
                tracking = point if row["converged"] == "1" and row["loc_state"] == "tracking" else None
                for name, reported in (("visible", point), ("tracking_converged", tracking)):
                    tick = (None, reported, stamp, None)
                    if stamp == previous:
                        # Conflicting same-tick events have no known order on the
                        # reference clock. Even a third row cannot undo this gap.
                        streams[name][-1] = (None, None, stamp, None)
                    else:
                        streams[name].append(tick)
                previous = stamp
    except FileNotFoundError:
        return None, "missing_log"
    except (OSError, ValueError, TypeError, csv.Error):
        return None, "invalid_log"
    if not streams["visible"]:
        return None, "empty_log"
    return streams, None


def recorded_ui_entry(session, reference, polygon, *, entry_times, strict_crossing, first_crossing,
                      crop_entry_times=None):
    """Return aggregate counts only, without aligning or filling UI coordinates.

    The visible stream reflects any finite dot, including a retained lost or
    coasting dot. The tracking subset requires logged converged tracking; this
    is a state filter, not proof that the dot advanced. The callbacks reuse the
    blind-replay truth/distance gates, then phone scoring additionally refuses
    crossings over an explicitly hidden or excluded tick. Crop membership
    uses the original visual timestamp in memory; crop ids, timestamps
    and per-visit results are never returned.
    """
    streams, reason = _read_streams(session / "ui.csv")
    if reason is not None:
        return {"available": False, "reason": reason}
    times = [time for time, _ in reference]
    if polygon is None or not times:
        return {"available": False, "reason": "missing_truth"}
    all_rows = streams["visible"]
    if not any(times[0] <= stamp <= times[-1] for _, _, stamp, _ in all_rows):
        return {"available": False, "reason": "no_truth_overlap"}
    entries = entry_times(reference, polygon)
    result = {"available": True, "entries": len(entries), "streams": {},
              "capture_start": _capture_start(session / "meta.json")}
    groups = None
    if crop_entry_times is not None:
        cropped = frozenset(crop_entry_times)
        if cropped <= set(entries):
            groups = {
                True: {"visual_entries": len(cropped), "streams": {}},
                False: {"visual_entries": len(entries) - len(cropped), "streams": {}},
            }
            result["crop_eligibility"] = {"available": True, "eligible": groups[True],
                                          "not_eligible": groups[False]}
        else:
            # A foreign or mismatched reference must not become a false zero
            # in either bucket; leave all-visit phone totals untouched.
            result["crop_eligibility"] = {"available": False, "reason": "crop_truth_mismatch"}
    for name, rows in streams.items():
        split = {key: {"matched": 0, "observed": 0} for key in (True, False)}
        outcomes = Counter()
        observed = 0
        for entry in entries:
            is_observed, outcome = strict_crossing(rows, reference, times, polygon, entry, lookahead=False)
            if outcome in {"matched", "no_crossing_continuously_outside"}:
                window = [(stamp, point) for _, point, stamp, _ in rows
                          if entry - 1000 <= stamp <= entry + 3000]
                if outcome == "matched":
                    first = first_crossing([(stamp, point) for stamp, point in window if point is not None], polygon)
                    if first is not None and any(first[0] < stamp < first[2] and point is None
                                                 for stamp, point in window):
                        outcome = "reporting_gap"
                elif any(point is None for _, point in window):
                    outcome = "no_crossing_sparse_reports"
            observed += is_observed
            outcomes[outcome] += 1
            if groups is not None:
                bucket = split[entry in cropped]
                bucket["matched"] += outcome == "matched"
                bucket["observed"] += is_observed
        result["streams"][name] = {
            "finite_ticks": sum(point is not None for _, point, _, _ in rows),
            "matched": outcomes["matched"],
            "observed": observed,
            "eligible": len(entries),
            "crossing_outcomes": dict(sorted(outcomes.items())),
        }
        if groups is not None:
            for key, counts in split.items():
                groups[key]["streams"][name] = counts
    return result
