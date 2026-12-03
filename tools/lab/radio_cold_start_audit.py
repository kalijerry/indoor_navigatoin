"""Score cold-start exports offline. Only aggregate counts leave this tool.

Reference is used after inference. First publication means the first published
tick in the export; hpass-eval's normal export can omit ticks without reference.
Do not interpret seeds as independent routes or this report as runtime evidence
about the specific sensor that caused a difference.
"""
import argparse
from collections import Counter, defaultdict
from dataclasses import dataclass
import csv
import json
import math
from pathlib import Path


REQUIRED = {"session", "run", "t_ms", "published", "est_x", "est_y", "ref_x", "ref_y"}
NEAR_CM = 200
WRONG_CM = 500
JUMP_CM = 300
CONTIGUOUS_MS = 500


class AuditError(ValueError):
    """Messages must not echo raw track values, paths or identifiers."""


@dataclass(frozen=True)
class Tick:
    stamp: int
    shown: tuple[float, float] | None
    truth: tuple[float, float] | None

    @property
    def band(self):
        if self.shown is None:
            return "unpublished"
        if self.truth is None:
            return "unscoreable"
        error = math.dist(self.shown, self.truth)
        return "near" if error <= NEAR_CM else "wrong" if error > WRONG_CM else "intermediate"


def _point(x, y):
    if x == y == "":
        return None
    pair = float(x), float(y)
    if not all(map(math.isfinite, pair)):
        raise ValueError
    return pair


def load_track(path):
    runs = defaultdict(list)
    try:
        with path.open(encoding="utf-8", newline="") as f:
            rows = csv.DictReader(f, strict=True)
            fields = rows.fieldnames or []
            if not REQUIRED.issubset(fields) or len(fields) != len(set(fields)):
                raise ValueError
            for row in rows:
                run, stamp = int(row["run"]), int(row["t_ms"])
                session = row["session"]
                if not session or run < 1 or stamp < 0 or row["published"] not in {"0", "1"}:
                    raise ValueError
                prior = runs[session, run]
                if prior and stamp <= prior[-1].stamp:
                    raise ValueError
                is_published = row["published"] == "1"
                shown = _point(row["est_x"], row["est_y"]) if is_published else None
                if is_published and shown is None:
                    raise ValueError
                prior.append(Tick(stamp, shown, _point(row["ref_x"], row["ref_y"])))
    except (TypeError, ValueError, OSError, csv.Error):
        raise AuditError("Invalid or nonchronological track export.") from None
    if not runs:
        raise AuditError("No replay runs in export.")
    return runs


def summarize(runs):
    first, later, tick_bands = Counter(), Counter(), Counter()
    jumps = Counter()
    aligned = 0
    for rows in runs.values():
        start = next((i for i, t in enumerate(rows) if t.shown is not None), None)
        first_band = rows[start].band if start is not None else "no_publication"
        first[first_band] += 1
        aftermath = {t.band for t in rows[start + 1:]} if start is not None else set()
        later["first_wrong_then_observed_near"] += first_band == "wrong" and "near" in aftermath
        later["first_near_then_observed_wrong"] += first_band == "near" and "wrong" in aftermath
        aligned += sum(t.truth is not None for t in rows)
        tick_bands.update(t.band for t in rows if t.truth is not None)
        prev, previous_i = None, None
        for i, tick in enumerate(rows):
            if tick.shown is None:
                continue
            if prev is not None and math.dist(prev.shown, tick.shown) > JUMP_CM:
                continuous = i == previous_i + 1 and tick.stamp - prev.stamp <= CONTIGUOUS_MS
                jumps["adjacent_reports" if continuous else "after_gap"] += 1
            prev, previous_i = tick, i
    return {"routes": len({session for session, _ in runs}), "route_seed_runs": len(runs),
            "first_exported_publication": dict(sorted(first.items())),
            "later_transitions": dict(sorted(later.items())), "truth_ticks": aligned,
            "published_with_truth": aligned - tick_bands["unpublished"],
            "near_within_2m_ticks": tick_bands["near"], "wrong_over_5m_ticks": tick_bands["wrong"],
            "exported_report_jumps_over_3m": dict(sorted(jumps.items()))}


def compare(base, candidate):
    """Require paired route/seed/timestamp and identical truth; no denominator drift."""
    if base.keys() != candidate.keys():
        raise AuditError("Different route/seed cohorts.")
    transitions = Counter()
    for key, left in base.items():
        right = candidate[key]
        if len(left) != len(right):
            raise AuditError("Different replay clocks or reference.")
        for a, b in zip(left, right):
            if a.stamp != b.stamp or a.truth != b.truth:
                raise AuditError("Different replay clocks or reference.")
            if a.truth is not None and a.band != b.band:
                transitions[f"{a.band}_to_{b.band}"] += 1
    return {"baseline": summarize(base), "candidate": summarize(candidate),
            "changed_truth_tick_bands": dict(sorted(transitions.items()))}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    args = parser.parse_args(argv)
    try:
        report = compare(load_track(args.baseline), load_track(args.candidate))
    except AuditError as exc:
        parser.exit(2, f"{exc}\n")
    print(json.dumps(report, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
