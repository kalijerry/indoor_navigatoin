#!/usr/bin/env python3
"""Office-v1 development replay of bounded local three-axis refinement.

Rank retrieval and published fixes have different denominators. Shadow coordinates
are never fed back into the filter, the release gate, or the magnetic search.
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

from blind_vector_sequence import VectorIndex
from magnetic_distinctiveness import MagneticDistinctiveness
from office_cold_research import (AGREEMENT_CM, BlindPath, cold, continuity, dev,
                                  filtered_tracks, paired_summary)
from office_cold_sensors import imu_samples, odometry, training_tracks
from vector_local_geometry import LocalGeometry
from vector_local_refinement import LocalRefiner
from vector_track_refinement import TrackRefiner

CUTS_M = (5, 8, 10, 12, 15, 20)
MODES = ("coarse", "continuous", "trace")
SHADOWS = (*MODES, "consensus")


def xy(candidate):
    return candidate.x_cm, candidate.y_cm


class Proposals:
    """One query-only view shared across seeds with identical odometry."""
    def __init__(self, path, geometry, grid, trace):
        self.path = path
        self.geometry = geometry
        self.grid = grid
        self.trace = trace
        self.propose = lru_cache(maxsize=128)(self._propose)

    def _propose(self, t):
        match = self.path.search(t).vector
        if not match.candidates:
            return match.status, {}
        seed = match.candidates[0]
        query = self.path.query(t)
        # Missing geometric support means no correction. The original can
        # still be ranked for diagnostics, never considered a valid move.
        options = {}
        for name, pose in (("coarse", seed), ("continuous", self.grid.refine(query, seed)),
                           ("trace", self.trace.refine(query, seed))):
            options[name] = (pose, self.geometry.allows(query, seed, pose))
        return match.status, options

    def unique(self, t):
        # The two local fits cannot upgrade a rejected query. Compute them
        # for non-unique matches only at the retrieval diagnostics' cut times.
        if self.path.search(t).vector.status != "unique":
            return {}
        _, options = self.propose(t)
        seed = options["coarse"][0]
        # These fits share the same measurements. Averaging the coordinates
        # is a sensitivity test, never an additional vote for uniqueness.
        valid = [xy(pose) for pose, clear in options.values() if clear]
        if len(valid) < 2:
            return dict(options, consensus=(seed, False))
        x, y = (sum(values)/len(values) for values in zip(*valid))
        mean = replace(seed, x_cm=x, y_cm=y)
        clear = self.geometry.allows(self.path.query(t), seed, mean)
        return dict(options, consensus=(mean, clear))


def corrected_position(position, seed, pose, geometry):
    """A bounded midpoint, only inside an already compatible hypothesis."""
    if (math.dist(position, xy(seed)) > AGREEMENT_CM or math.dist(position, xy(pose)) > AGREEMENT_CM
            or not geometry.allows_correction(position, xy(pose))):
        return position
    return (position[0] + pose.x_cm) / 2, (position[1] + pose.y_cm) / 2


def shadows(frames, proposals):
    """Never create, suppress or shift the timestamp of a published frame."""
    outputs = {key: [] for key in SHADOWS}
    for u in frames:
        options = proposals.unique(u.t_ms) if u.position is not None else {}
        for key, track in outputs.items():
            point = u.position
            if options:
                seed = options["coarse"][0]
                pose, allowed = options[key]
                if allowed:
                    point = corrected_position(point, seed, pose, proposals.geometry)
            if point != u.position and track and track[-1].position is not None:
                last = track[-1]
                if u.t_ms - last.t_ms <= cold.MAX_STATE_AGE_MS and (
                        math.dist(last.position, point) > 300
                        or not proposals.geometry.allows_correction(last.position, point)):
                    point = u.position
            track.append(u if point == u.position else replace(u, position=point))
    return outputs


def retrieval(trial, proposals, horizon):
    """The reference determines only eligibility, the cut, and the final error."""
    ref = trial.reference
    target = ref.at_distance(ref.at(trial.start_ms)[1] + horizon * 100)
    if target is None or target[0] > trial.end_ms:
        return None
    cutoff = target[0] + trial.offset
    times = proposals.path.times
    i = bisect_right(times, cutoff) - 1
    fresh = i >= 0 and cutoff - times[i] <= cold.MAX_STATE_AGE_MS
    status, options = proposals.propose(times[i]) if fresh else ("no_recent_pdr", {})
    record = {}
    for name in MODES:
        err = None
        changed = blocked = False
        if options:
            seed = options["coarse"][0]
            candidate, clear = options[name]
            blocked = not clear
            chosen = candidate if clear else seed
            changed = xy(chosen) != xy(seed)
            err = math.dist(target[1], xy(chosen)) / 100
        record[name] = dict(session=trial.session.label, status=status, error=err, moved=changed,
                            blocked=blocked, within1m=err is not None and err <= 1,
                            within3m=err is not None and err <= 3, wrong5m=err is not None and err > 5,
                            unique_correct=status == "unique" and err is not None and err <= 1,
                            unique_wrong=status == "unique" and err is not None and err > 5)
    return record


def summarize_retrieval(records):
    summary = {}
    for name in MODES:
        rows = [r[name] for r in records]
        pairs = [(r["coarse"], r[name]) for r in records]
        result = {key: cold.rate(rows, key) for key in (
            "within1m", "within3m", "wrong5m", "moved", "blocked", "unique_correct", "unique_wrong")}
        result["status"] = dict(Counter(row["status"] for row in rows))
        result["errors_m"] = cold.distribution(row["error"] for row in rows if row["error"] is not None)
        result["paired_1m"] = dict(cold.paired_interval(pairs, "within1m"),
                                   gained=sum(b["within1m"] and not a["within1m"] for a, b in pairs),
                                   lost=sum(a["within1m"] and not b["within1m"] for a, b in pairs))
        summary[name] = result
    return summary


def evaluate_fold(temp, trials, updates, field, geometry, tracks, rows, queries, counts):
    index = VectorIndex([[p for trace in session for p in trace] for session in tracks])
    grid = LocalRefiner(index)
    trace = TrackRefiner(tracks)
    floor = LocalGeometry(geometry)
    quality = MagneticDistinctiveness(cold.read_json(field), geometry)
    support = cold.coverage_sampler(field)
    motion = odometry(temp / "odo.csv")
    if set(motion) != set(updates):
        raise ValueError("unpaired motion and track")
    for trial in trials:
        imu = list(imu_samples(temp / "cold" / trial.name / "imu.csv"))
        paths = {}
        for seed in range(1, dev.SEEDS + 1):
            key = trial.name, seed
            steps = tuple(motion[key])
            if steps not in paths:
                paths[steps] = Proposals(BlindPath(imu, steps, index), floor, grid, trace)
            proposals = paths[steps]
            gated = filtered_tracks(updates[key], proposals.path, quality, defaultdict(Counter))["rolling_grace"]
            frames = {"pf": updates[key], "rolling_grace": gated, **shadows(gated, proposals)}
            for name, track in frames.items():
                original = [replace(u, t_ms=u.t_ms-trial.offset) for u in track]
                rows[name].append({**cold.score_trial(trial, original, support), "seed": seed})
                for h in (10, 20):
                    counts[name][h].update(continuity(trial, original, h))
            if seed == 1:
                for h in CUTS_M:
                    record = retrieval(trial, proposals, h)
                    if record is not None:
                        queries[h].append(record)
        for proposals in paths.values():
            proposals.propose.cache_clear()
            proposals.path.search.cache_clear()


def run(args):
    sessions, entries, geometry = dev.load_sessions(args)
    if not 0 < geometry["width"] * geometry["height"] <= 1000 * 10000:
        raise ValueError("expected a small office map in centimeters")
    cache = {}
    rows = defaultdict(list)
    queries = defaultdict(list)
    counts = defaultdict(lambda: defaultdict(Counter))
    for held, session in sessions.items():
        training = [s.directory for name, s in sessions.items() if name != held]
        for directory in training:
            if directory not in cache:
                cache[directory] = training_tracks(directory, entries[directory.name], geometry["originOffsetCm"])
        with tempfile.TemporaryDirectory() as tmp:
            temp = Path(tmp)
            trials, updates, field = dev.evaluate_fold(args, training, session, temp, odometry=True,
                                                       start_offset_cm=args.start_offset_cm)
            evaluate_fold(temp, trials, updates, field, geometry, [cache[d] for d in training],
                          rows, queries, counts)
    if not queries[10]:
        raise ValueError("no eligible ten-meter windows")
    summaries = {k: dev.summary(group) for k, group in rows.items()}
    return dict(protocol="office-v1-dev-vector-local-v1", folds=len(sessions), seeds=dev.SEEDS,
                evaluator_sha256=hashlib.sha256(args.eval.read_bytes()).hexdigest(),
                mask_sha256=hashlib.sha256(dev.MASK.read_bytes()).hexdigest(),
                max_starts_per_session=args.max_starts_per_session, start_offset_cm=args.start_offset_cm,
                retrieval_first_seed={h: summarize_retrieval(queries[h]) for h in CUTS_M},
                positions=summaries, continuity=counts,
                paired_vs_rolling_grace={k: paired_summary(rows["rolling_grace"], rows[k]) for k in SHADOWS})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, required=True)
    parser.add_argument("--eval", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--max-starts-per-session", type=int, default=2, help="0 selects every 2 m start")
    parser.add_argument("--start-offset-cm", type=int, choices=(0, 100), default=0,
                        help="use 100 for the interleaved sensitivity check on the same reference walks")
    parser.set_defaults(office_site="office-v1", office_corridor=dev.MASK, eval_timeout_s=1200)
    args = parser.parse_args()
    if args.max_starts_per_session < 0 or args.out.resolve().is_relative_to(args.data.resolve()):
        parser.error("require nonnegative start limit and output outside read-only data")
    try:
        args.out.write_text(json.dumps(run(args), indent=2, allow_nan=False) + "\n", encoding="utf-8")
    except (OSError, KeyError, TypeError, ValueError, subprocess.TimeoutExpired) as exc:
        parser.error(f"local replay failed ({type(exc).__name__})")


if __name__ == "__main__":
    main()
