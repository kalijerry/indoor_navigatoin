#!/usr/bin/env python3
"""在 sim_small.py --drift imu 的 office 或 pair 上配对回放两个 hpass-eval。

仅作合成回归，不代表手机实测精度。两个版本共用盲窗、种子和建图会话。
truth.csv 只用于选窗和事后评分。输出只含聚合结果，不写 Lab 基线。

python3 tools/bench/sim_small.py /tmp/sim-office --layout office --drift imu --right-handed-imu --seed 1
python3 tools/lab/small_map_cold_replay.py /tmp/sim-office \
  --baseline-eval /path/to/base/hpass-eval --candidate-eval /path/to/head/hpass-eval
"""

import argparse
from dataclasses import replace
import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory

import cold_start_replay as replay


METRICS = ("within1m_at10", "first_fix_within1m_by10", "active10", "nofix10",
           "wrong10", "wrong20", "nofix20", "wrong_at10_given_active", "wrong20_given_publish")


def load_sim(root):
    if "," in str(root):  # hpass-eval splits --build on commas.
        raise ValueError("expected an unambiguous simulation path")
    info = replay.read_json(root / "manifest.json")
    if info.get("layout") not in ("office", "pair") or info.get("drift") != "imu":
        raise ValueError("expected sim_small --layout office|pair --drift imu")
    if replay.read_json(root / "map.json").get("floorName") != f"sim-{info['layout']}":
        raise ValueError("mismatched simulated floor")
    for group in ("build", "test"):
        names = info.get(group)
        if not names or names != [f"sim_{group}_{i:02d}" for i in range(len(names))]:
            raise ValueError("expected original sim_small session list")
        for name in names:
            directory = root / group / name
            meta = replay.read_json(directory / "meta.json")
            if meta.get("source") != "sim_small" or meta.get("purpose") != group:
                raise ValueError("expected simulated sessions only")
            if meta.get("right_handed_imu", False) != info.get("right_handed_imu", False):
                raise ValueError("mixed simulated IMU conventions")
            if meta.get("path_model") != info.get("path_model"):
                raise ValueError("mixed simulated path conventions")
    return info


def prepare(root, info, limit, destination):
    trials = []
    for name in info["test"]:
        directory = root / "test" / name
        refs = replay.reference_groups(directory / "truth.csv").get(None, ())
        session = replay.Session(name, "sim_small", directory, refs, *replay.imu_range(directory))
        selected = [(ref, start, end) for ref, mode, start, end in replay.choose_trials(session, limit)
                    if mode == "cold"]
        if not selected:
            raise ValueError("no simulated cold-start windows in a test session")
        for index, (ref, start, end) in enumerate(selected):
            trial = replay.Trial(f"{name}-{index}", session, ref, "cold", start, end)
            replay.write_trial(trial, destination / trial.name)
            trials.append(trial)
    return trials


def score(trial, seed, updates, has_support):
    # The evaluator sees a shifted clock. Restore it before comparing with the reference.
    original = [replace(item, t_ms=item.t_ms - trial.offset) for item in updates]
    row = replay.score_trial(trial, original, has_support)
    row["seed"] = seed
    # A bad first publication remains bad even if the filter corrects itself by 10 m.
    row["first_fix_within1m_by10"] = (
        not row["nofix10"] and row["first_fix_error_m"] <= 1
    ) if row["eligible10"] else None
    row["wrong_at10_given_active"] = row["error10_m"] > 5 if row["active10"] else None
    row["wrong20_given_publish"] = row["wrong20"] if row["nofix20"] is False else None
    return row


def run_arm(binary, arm, root, info, trials, seeds, temp):
    output = temp / f"{arm}.csv"
    field = temp / f"{arm}.json"
    build = ",".join(str(root / "build" / name) for name in info["build"])
    replay.evaluator(argparse.Namespace(eval=binary, eval_timeout_s=3600), [
        "--map", str(root / "map.json"), "--build", build, "--test", str(temp / "cold"),
        "--track-out", str(output), "--field-out", str(field), "--runs", str(seeds),
        "--map-build", "fusion", "--rooms", "--blind-track", "--cold-sequence", "0", *replay.BASIC_FLAGS])
    updates = replay.load_track(output)
    keys = [(trial, seed) for trial in trials for seed in range(1, seeds + 1)]
    if set(updates) != {(trial.name, seed) for trial, seed in keys}:
        raise ValueError(f"unmatched {arm} tracks")
    has_support = replay.coverage_sampler(field)
    return [score(trial, seed, updates[trial.name, seed], has_support) for trial, seed in keys]


def summarize(before, after):
    pairs = list(zip(before, after, strict=True))
    if any(any(a[k] != b[k] for k in ("session", "window", "seed")) for a, b in pairs):
        raise ValueError("unpaired cold-start results")
    summary = {"attempts": len(pairs), "windows": len({row["window"] for row in before}),
               "sessions": len({row["session"] for row in before})}
    for arm, rows in (("baseline", before), ("candidate", after)):
        summary[arm] = {field: replay.rate(rows, field) for field in METRICS}
    # Conditional rates in each arm use its own publications. Pair only common support.
    summary["paired_session_bootstrap"] = {
        field: {**replay.paired_interval(pairs, field),
                "n": sum(a[field] is not None and b[field] is not None for a, b in pairs)}
        for field in METRICS}
    return summary


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("sim", type=Path)
    parser.add_argument("--baseline-eval", required=True, type=Path)
    parser.add_argument("--candidate-eval", required=True, type=Path)
    parser.add_argument("--seeds", type=int, default=3)
    parser.add_argument("--max-starts-per-session", type=int, default=2, help="0 selects all 2 m grid starts")
    parser.add_argument("--out", type=Path)
    args = parser.parse_args(argv)
    root = args.sim.resolve()
    if args.seeds < 1 or args.max_starts_per_session < 0:
        parser.error("seeds must be positive and the window limit nonnegative")
    if args.out and args.out.resolve().is_relative_to(root):
        parser.error("write the report outside the read-only simulation directory")
    info = load_sim(root)
    binaries = {"baseline": args.baseline_eval.resolve(), "candidate": args.candidate_eval.resolve()}
    with TemporaryDirectory() as workspace:
        temp = Path(workspace)
        trials = prepare(root, info, args.max_starts_per_session, temp / "cold")
        results = [run_arm(binary, arm, root, info, trials, args.seeds, temp) for arm, binary in binaries.items()]
    report = {
        "scope": "sim_small synthetic IMU regression only, not device accuracy",
        "protocol": "blind pdr-imu, rooms, no BLE or compass, fusion map, cold-sequence 0",
        "path_model": info.get("path_model", "legacy_centers"),
        "imu_axes": "right_handed" if info.get("right_handed_imu") else "legacy_mirrored",
        "layout": info["layout"], "simulation_seed": info["seed"], "build_sessions": len(info["build"]),
        "seeds": args.seeds, "max_starts_per_session": args.max_starts_per_session,
        "eval_sha256": {arm: hashlib.sha256(path.read_bytes()).hexdigest() for arm, path in binaries.items()},
        "paired_definition": "candidate minus baseline, resampled by session on jointly eligible attempts",
        **summarize(*results),
    }
    encoded = json.dumps(report, ensure_ascii=False, allow_nan=False, indent=2)
    if args.out:
        args.out.write_text(encoded + "\n", encoding="utf-8")
    else:
        print(encoded)


if __name__ == "__main__":
    main()
