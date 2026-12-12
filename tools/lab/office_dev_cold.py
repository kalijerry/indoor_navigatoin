#!/usr/bin/env python3
"""Offline office-v1 dev survey LOO. Only aggregate cold-start scores leave the temporary directory.

Supply a directory with map.json and the seven approved, unpacked survey directories.
Run once per evaluator on the same input. AR poses and registration edits are scoring
references only for the held-out walk. This is a development diagnostic, not a sealed test.
"""
import argparse
from dataclasses import replace
import hashlib
import json
import math
from pathlib import Path
import subprocess
import sys
import tempfile

import cold_start_replay as cold
from office_dataset import approved_surveys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ar_survey_summaries as survey  # noqa: E402
from magmap import initial_phi, rot  # noqa: E402

MASK = Path(__file__).with_name("office-corridor-mask.geojson")
SEEDS = 3


def registered_reference(row, files, origin):
    """Reconstruct a single start + heading frame, then apply the reviewed map-space edits."""
    meta, quality = (json.loads(files[key]) for key in ("meta.json", "quality.json"))
    if meta.get("map_id") != row["map_id"] or meta.get("survey") is not True or quality.get("kept") is not True:
        raise ValueError("unverified survey identity or quality")
    pose = survey.parse_poses(survey.csv_rows(files["arkit_pose.csv"]), round(1000 * row["arkit_time_shift_s"]))
    anchors = survey.parse_anchors(files["anchors.csv"])
    start = next((a for a in anchors if a["kind"] == "start"), None)
    phi = initial_phi(anchors, pose)
    if not start or phi is None:
        raise ValueError("no anchored survey frame")
    # Catch clock/frame mismatches before attributing their effects to the localizer.
    for anchor in anchors:
        if anchor["kind"] == "end":  # recorded after pose logging stops
            continue
        point = pose.at(anchor["t"])
        if point is None or math.dist(point[:2], anchor["a"]) > 20:
            raise ValueError("survey clock failed anchor check")
    sx, sy = [p + current - old for p, current, old in zip(start["p"], origin, meta["map_origin_offset_cm"], strict=True)]
    ax, az = start["a"]
    drops = survey.spans(quality["droppedSpansMs"])
    edits = row["registration_segments"]
    if not edits or any(e["deleted"] or e["t0Ms"] >= e["t1Ms"] for e in edits) or any(
            a["t1Ms"] != b["t0Ms"] for a, b in zip(edits, edits[1:])):
        raise ValueError("expected continuous approved registration")
    # A fixed 10 Hz grid from the first registered timestamp. Half-open intervals
    # make each shared boundary belong to the following edit. Include the last end.
    samples, refs = [], []
    for i, edit in enumerate(edits):
        px, py = edit["pivotX"], edit["pivotY"]
        angle = math.radians(edit["rotDeg"])
        first = edit["t0Ms"] + (edits[0]["t0Ms"] - edit["t0Ms"]) % 100
        for t in range(first, edit["t1Ms"] + int(i == len(edits) - 1), 100):
            point = pose.at(t)
            if not point or not point[2] or survey.containing(drops, t) is not None:
                continue
            # Never bridge a reviewed exclusion, even one shorter than a sample.
            if samples and any(samples[-1][0] < b and a < t for a, b in drops):
                refs.extend(cold.reference_segments(samples))
                samples = []
            x, y = rot((point[0] - ax, point[1] - az), phi)
            dx, dy = rot((x + sx - px, y + sy - py), angle)
            samples.append((t, px + dx + edit["dx"], py + dy + edit["dy"]))
    refs.extend(cold.reference_segments(samples))
    return tuple(refs)


def evaluate_fold(args, training, session, temp, *, odometry=False, adapt_stride=False, start_offset_cm=0):
    tests = temp / "cold"
    trials = []
    for ref, mode, start, end in cold.choose_trials(session, args.max_starts_per_session,
                                                    start_offset_cm=start_offset_cm):
        if mode == "cold":
            trial = cold.Trial(f"window-{len(trials)}", session, ref, mode, start, end)
            cold.write_trial(trial, tests / trial.name)
            trials.append(trial)
    if not trials:
        raise ValueError("no eligible windows in an approved fold")
    track, field = temp / "track.csv", temp / "field.json"
    flags = ["--odo-out", str(temp / "odo.csv")] if odometry else []
    if adapt_stride:
        flags.append("--startup-stride-adaptation")
    cold.evaluator(args, ["--map", str(args.data / "map.json"), "--build", ",".join(map(str, training)),
                          "--test", str(tests), "--runs", str(SEEDS), "--track-out", str(track),
                          "--field-out", str(field), "--map-build", "production", *cold.BASIC_FLAGS,
                          "--rooms", "--cold-sequence", "0", "--blind-track", *flags])
    updates = cold.load_track(track)
    expected = {(t.name, seed) for t in trials for seed in range(1, SEEDS + 1)}
    if set(updates) != expected:
        raise ValueError("incomplete evaluator output")
    return trials, updates, field


def run_fold(args, training, session, temp):
    trials, updates, field = evaluate_fold(args, training, session, temp)
    supported = cold.coverage_sampler(field)
    for trial in trials:
        for seed in range(1, SEEDS + 1):
            rows = [replace(u, t_ms=u.t_ms - trial.offset) for u in updates[trial.name, seed]]
            yield cold.score_trial(trial, rows, supported)


def summary(rows):
    for row in rows:
        row["first_within1m_by10"] = None if not row["eligible10"] else (
            not row["nofix10"] and row["first_fix_error_m"] <= 1)
        for distance in (10, 20):
            published = row[f"nofix{distance}"] is False
            row[f"wrong{distance}_given_publish"] = row[f"wrong{distance}"] if published else None
    return dict(windows=len(rows) // SEEDS, attempts=len(rows), seeds=SEEDS,
                **{key: cold.rate(rows, key) for key in ("first_within1m_by10", "within1m_at10", "within2m_at10",
                                                        "unique10", "active10", "nofix10", "wrong10", "wrong20",
                                                        "wrong10_given_publish", "wrong20_given_publish", "active20",
                                                        "within1m_at20", "nofix20")})


def load_sessions(args):
    doc = cold.read_json(survey.MANIFEST)
    _, names = approved_surveys(doc)
    entries = {r["name"]: r for r in doc["sets"]["dev"]}
    data = args.data.resolve()
    floor = data / "map.json"
    geometry = cold.map_root(floor)
    if "magField" in geometry or "," in str(data):
        raise ValueError("expected a floor plan and an unambiguous input path")
    mask, _ = cold.private_mask(args, args.office_site, floor)
    if mask is None:
        raise ValueError("corridor mask outside the floor plan")
    sessions = {}
    for name in names:
        directory = data / name
        if directory.resolve() != directory or any(
                (directory / leaf).is_symlink() or not (directory / leaf).is_file()
                for leaf in ("imu.csv", "mag_raw.csv", *survey.LEAVES)):
            raise ValueError("missing or redirected dev inputs")
        files = survey.local_inputs(data, entries[name])
        if json.loads(files["meta.json"]).get("map_frame_id") != geometry["frameId"]:
            raise ValueError("survey frame does not match the floor plan")
        refs = registered_reference(entries[name], files, geometry["originOffsetCm"])
        parts = [part for ref in refs for part in mask.clip(ref)]
        sessions[name] = cold.make_session("office-v1", "registered_survey", directory, parts)
    return sessions, entries, geometry


def run(args):
    sessions, _, _ = load_sessions(args)
    rows = []
    for held, session in sessions.items():
        training = [item.directory for key, item in sessions.items() if key != held]
        with tempfile.TemporaryDirectory() as temp:
            rows.extend(run_fold(args, training, session, Path(temp)))
    return dict(protocol="office-v1-dev-corridor-loo-10hz", folds=len(sessions),
                max_starts_per_session=args.max_starts_per_session,
                evaluator_sha256=hashlib.sha256(args.eval.read_bytes()).hexdigest(),
                mask_sha256=hashlib.sha256(MASK.read_bytes()).hexdigest(), **summary(rows))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, required=True)
    parser.add_argument("--eval", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--max-starts-per-session", type=int, default=2, help="0 for every 2 m grid start")
    parser.set_defaults(office_site="office-v1", office_corridor=MASK, eval_timeout_s=600)
    args = parser.parse_args()
    if args.out.resolve().is_relative_to(args.data.resolve()):
        parser.error("write reports outside the read-only data directory")
    if args.max_starts_per_session < 0:
        parser.error("expected nonnegative start limit")
    try:
        report = run(args)
        args.out.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    except (OSError, KeyError, TypeError, ValueError, subprocess.TimeoutExpired) as exc:
        parser.error(f"office-v1 replay failed ({type(exc).__name__}). Check dev inputs and evaluator.")


if __name__ == "__main__":
    main()
