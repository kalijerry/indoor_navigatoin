#!/usr/bin/env python3
"""Paired office-v1 development experiments. No changes to App defaults or on-disk maps.

Exact control plus the startup stride arm use the same Swift evaluator. Each
arm also gets independent post-filter replays. Only aggregate counts leave
the workspace. A pass merely releases an existing PF fix, never an alternative.
"""
import argparse
from bisect import bisect_right
from collections import Counter, defaultdict
from dataclasses import replace
from functools import lru_cache
import hashlib
import json
import math
from pathlib import Path
import subprocess
import tempfile

from blind_vector_sequence import VectorIndex, query_sequence
from magnetic_distinctiveness import MagneticDistinctiveness
import office_dev_cold as dev
from office_cold_sensors import imu_samples, odometry, query_samples, training_session

cold = dev.cold
GATES = ("quality", "vector", "combined", "veto", "shortlist")
KEYS = ("first_within1m_by10", "within1m_at10", "active10", "wrong10", "wrong20")
RETRY_CM = 100.
AGREEMENT_CM = 150.


def compatible(vector, position):
    """Ranking diagnostic only. Retain poor fits to separate ranking from calibration."""
    return any(math.dist((c.x_cm, c.y_cm), position) <= 300 for c in vector.candidates[:3])


def decide(quality, vector, position):
    """A unique remote vector match contradicts the PF. Lack of a match is inconclusive."""
    unique = vector.status == "unique"
    best = vector.candidates[0] if unique else None
    agreement = unique and math.dist((best.x_cm, best.y_cm), position) <= AGREEMENT_CM
    # Both see the same field. Never multiply probabilities or count agreement twice.
    conflict = unique and not agreement
    # A less restrictive comparison: hold only on explicit remote counter-evidence.
    distant = unique and math.dist((best.x_cm, best.y_cm), position) > 300
    veto = distant or quality["evidence"] == "remote_better_fit"
    return {"quality": quality["allow"], "vector": agreement, "veto": not veto,
            "shortlist": compatible(vector, position),
            "combined": not conflict and (quality["allow"] or (
                agreement and quality["reason"] in {"no_remote_support", "remote_ambiguous",
                                                     "flat_observations"}))}


class BlindPath:
    """One sanitized IMU stream and a seed's PDR. No access to the test reference."""

    def __init__(self, sensors, steps, index):
        self.steps = steps
        self.index = index
        self.times = [row[0] for row in steps]
        self.scalar, self.vectors = query_samples(sensors, steps)
        self.scalar_times = [row.t_ms for row in self.scalar]
        self.vector_times = [row.t_ms for row in self.vectors]
        self.search = lru_cache(maxsize=128)(self._search)

    def observations(self, t):
        return self.scalar[:bisect_right(self.scalar_times, t)]

    def query(self, t):
        i = bisect_right(self.times, t)
        samples = self.vectors[:bisect_right(self.vector_times, t)]
        return query_sequence(samples, self.steps[:i])

    def _search(self, t):
        return self.index.search(self.query(t))


def filtered_tracks(updates, path, quality, reasons):
    """Evaluate first fix, then retry after motion. Recheck on a loss or discontinuous fix.

    Each first-fix arm latches independently. The two rolling arms keep checking
    after release. A later decision never changes already evaluated frames.
    """
    outputs = {key: [] for key in (*GATES, "rolling", "rolling_grace")}
    released = set()
    rolling = grace = False
    last_position = last_step = None
    since_check = math.inf
    if [u.t_ms for u in updates] != path.times:
        raise ValueError("inconsistent track and odometry clocks")
    for u, step in zip(updates, path.steps, strict=True):
        if last_step is not None:
            since_check += math.dist(last_step[1:], step[1:])
        if (u.position is None or last_position is None or
                math.dist(u.position, last_position) > 300 or
                (last_step is not None and u.t_ms - last_step[0] > cold.MAX_STATE_AGE_MS)):
            released.clear()
            rolling = grace = False
            since_check = math.inf
        if u.position is not None and since_check >= RETRY_CM:
            v = path.search(u.t_ms).vector
            previous_match = rolling
            if len(released) < len(GATES):
                q = quality.review(u.t_ms, u.position, path.observations(u.t_ms))
                if "quality" not in released:
                    reasons["quality"][q["reason"]] += 1
                if "vector" not in released:
                    reasons["vector"][v.reason or v.status] += 1
                decisions = decide(q, v, u.position)
                released.update(key for key, allowed in decisions.items() if allowed)
                rolling = decisions["shortlist"]
            else:
                rolling = compatible(v, u.position)
            # A single poor fit may bridge two matches. Never use the grace
            # state itself as evidence, or extend it over absent observations.
            grace = rolling or (previous_match and v.status == "poor_fit")
            since_check = 0.
        visibility = {"rolling": rolling, "rolling_grace": grace}
        for key, track in outputs.items():
            show = visibility.get(key, key in released)
            track.append(u if show else replace(u, position=None, filter_estimate=None))
        last_position, last_step = u.position, step
    return outputs


def continuity(trial, frames, horizon):
    """Count update frames and explicit losses up to first arrival, including non-publications."""
    ref = trial.reference
    target = ref.at_distance(ref.at(trial.start_ms)[1] + horizon * 100)
    if target is None or target[0] > trial.end_ms:
        return {}
    counts = dict(attempts=1, frames=0, published=0, within1m=0, wrong5m=0, interrupted=0)
    visible = False
    for frame in frames:
        if not trial.start_ms <= frame.t_ms <= target[0]:
            continue
        counts["frames"] += 1
        if frame.position is None:
            if visible:
                counts["interrupted"] = 1
            visible = False
            continue
        visible = True
        error = math.dist(ref.at(frame.t_ms)[0], frame.position)
        counts["published"] += 1
        counts["within1m"] += int(error <= 100)
        counts["wrong5m"] += int(error > 500)
    return counts


def score_retrieval(trial, path):
    """Diagnostic only. Reference determines the evaluation cut, never the search or its parameters."""
    ref = trial.reference
    target = ref.at_distance(ref.at(trial.start_ms)[1] + 1000)
    if target is None or target[0] > trial.end_ms:
        return None
    t, point = target
    cutoff = t + trial.offset
    i = bisect_right(path.times, cutoff) - 1
    fresh = i >= 0 and cutoff - path.times[i] <= cold.MAX_STATE_AGE_MS
    search = path.search(path.times[i]) if fresh else None
    result = {"session": trial.session.label}
    for mode in ("scalar", "vector"):
        match = getattr(search, mode) if search else None
        errors = [math.dist(point, (c.x_cm, c.y_cm)) for c in match.candidates] if match else []
        result[mode + "_status"] = match.status if match else "no_recent_pdr"
        for k in (1, 3, 5):
            result[f"{mode}_top{k}_1m"] = any(e <= 100 for e in errors[:k])
            result[f"{mode}_top{k}_3m"] = any(e <= 300 for e in errors[:k])
        unique = bool(match and match.status == "unique")
        result[mode + "_unique"] = unique
        result[mode + "_unique_correct_1m"] = unique and errors[0] <= 100
        result[mode + "_unique_wrong_5m"] = unique and errors[0] > 500
    return result


def retrieval_summary(rows):
    if not rows:
        return {}
    summary = {}
    for key in rows[0]:
        if key.endswith("_status"):
            summary[key] = dict(Counter(row[key] for row in rows))
        elif key != "session":
            summary[key] = cold.rate(rows, key)
    return summary


def paired_summary(control, candidate):
    pairs = list(zip(control, candidate, strict=True))
    if any((a["window"], a["session"], a["seed"]) != (b["window"], b["session"], b["seed"]) for a, b in pairs):
        raise ValueError("unpaired seed, session or window")
    result = {}
    for key in KEYS:
        if any((a[key] is None) != (b[key] is None) for a, b in pairs):
            raise ValueError("different eligibility")
        result[key] = {**cold.paired_interval(pairs, key),
                       "added": sum(b[key] is True and a[key] is False for a, b in pairs),
                       "removed": sum(a[key] is True and b[key] is False for a, b in pairs)}
    return result


def evaluate_streams(temp, trials, updates, field, quality, index, arms, retrieval, reasons, tracking):
    motion = odometry(temp / "odo.csv")
    if set(motion) != set(updates):
        raise ValueError("unpaired PDR streams")
    support = cold.coverage_sampler(field)
    for trial in trials:
        sensors = list(imu_samples(temp / "cold" / trial.name / "imu.csv"))
        paths = {}
        for seed in range(1, dev.SEEDS+1):
            key = trial.name, seed
            steps = tuple(motion[key])
            if steps not in paths:
                paths[steps] = BlindPath(sensors, steps, index)
            path = paths[steps]
            tracks = {"pf": updates[key], **filtered_tracks(updates[key], path, quality, reasons)}
            for name, frames in tracks.items():
                original = [replace(u, t_ms=u.t_ms-trial.offset) for u in frames]
                arms[name].append({**cold.score_trial(trial, original, support), "seed": seed})
                for horizon in (10, 20):
                    tracking[name][str(horizon)].update(continuity(trial, original, horizon))
            # Retrieval measures the proposal generator independent of PF randomness.
            if seed == 1:
                audit = score_retrieval(trial, path)
                if audit is not None:
                    retrieval.append(audit)
        for path in paths.values():
            path.search.cache_clear()


def run(args):
    sessions, entries, geometry = dev.load_sessions(args)
    if not 0 < geometry["width"] * geometry["height"] <= 1000 * 10000:
        raise ValueError("expected a small office map in centimeters")
    rows = defaultdict(lambda: defaultdict(list))
    retrieval = defaultdict(list)
    reasons = defaultdict(lambda: defaultdict(Counter))
    tracking = defaultdict(lambda: defaultdict(lambda: defaultdict(Counter)))
    diagnostics = []
    vectors = {}
    for held, session in sessions.items():
        training = [s.directory for name, s in sessions.items() if name != held]
        for directory in training:
            if directory not in vectors:
                vectors[directory] = training_session(directory, entries[directory.name], geometry["originOffsetCm"])
        index = VectorIndex([vectors[d] for d in training])
        comparison_field = None
        for arm in ("control", "startup"):
            with tempfile.TemporaryDirectory() as tmp:
                temp = Path(tmp)
                trials, updates, field = dev.evaluate_fold(args, training, session, temp, odometry=True,
                                                           adapt_stride=arm == "startup")
                training_map = cold.read_json(field)
                if arm == "control":
                    comparison_field = training_map
                    quality = MagneticDistinctiveness(training_map, geometry)
                    diagnostics.append({**quality.training_summary, "vector_cells": index.cell_count})
                elif training_map != comparison_field:
                    raise ValueError("paired evaluations built different training maps")
                evaluate_streams(temp, trials, updates, field, quality, index, rows[arm],
                                 retrieval[arm], reasons[arm], tracking[arm])
    summaries = {arm: {name: dev.summary(group) for name, group in gates.items()} for arm, gates in rows.items()}
    control = rows["control"]["pf"]
    if not summaries["control"]["pf"]["within1m_at10"]["n"]:
        raise ValueError("no windows reached 10 meters")
    paired = {arm: {name: paired_summary(control, group) for name, group in gates.items()}
              for arm, gates in rows.items()}
    return dict(protocol="office-v1-dev-registered-research-v1", folds=len(sessions),
                max_starts_per_session=args.max_starts_per_session,
                evaluator_sha256=hashlib.sha256(args.eval.read_bytes()).hexdigest(),
                mask_sha256=hashlib.sha256(dev.MASK.read_bytes()).hexdigest(),
                verified_vector_sessions=sum(bool(samples) for samples in vectors.values()),
                training_quality_by_fold=diagnostics, arms=summaries, paired_vs_control=paired,
                retrieval_at_10m_first_seed={k: retrieval_summary(v) for k, v in retrieval.items()},
                review_reasons=reasons, continuity=tracking)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, required=True)
    parser.add_argument("--eval", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--max-starts-per-session", type=int, default=2, help="0 selects every 2 m start")
    parser.set_defaults(office_site="office-v1", office_corridor=dev.MASK, eval_timeout_s=1200)
    args = parser.parse_args()
    if args.max_starts_per_session < 0 or args.out.resolve().is_relative_to(args.data.resolve()):
        parser.error("require nonnegative start limit and output outside read-only data")
    try:
        result = run(args)
        args.out.write_text(json.dumps(result, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    except (OSError, KeyError, TypeError, ValueError, subprocess.TimeoutExpired) as exc:
        parser.error(f"paired development replay failed ({type(exc).__name__})")


if __name__ == "__main__":
    main()
