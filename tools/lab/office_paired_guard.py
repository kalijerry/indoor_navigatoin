#!/usr/bin/env python3
"""Opt-in, read-only checks of aggregate JSON from office_wall_replay.py (not a merge decision)."""
import argparse
import json
import math
import re
import sys
from decimal import Decimal
from pathlib import Path


class Unknown(ValueError):
    """Insufficient or inconsistent evidence."""


class Regression(ValueError):
    """Observed violation of the checked guard."""


def require(condition, reason):
    if not condition:
        raise Unknown(reason)


def count(value):
    require(type(value) is int and value >= 0, "missing or invalid count")
    return value


def number(value):
    require(type(value) in (int, float) and 0 <= value <= sys.float_info.max and math.isfinite(value),
            "missing or invalid numeric metric")
    return value


def mapping(value):
    require(isinstance(value, dict), "missing aggregate")
    return value


def provenance(report, base, head, runs):
    require(report.get("dataset") == "office-v1", "wrong or missing dataset")
    require(base != head and all(re.fullmatch(r"[0-9a-f]{40}", sha) for sha in (base, head)),
            "two distinct full expected commit SHAs are required")
    require(report.get("baseline_commit") == base and report.get("candidate_commit") == head,
            "replay commits do not match the requested pair")
    require(report.get("candidate_worktree", False) is False, "worktree replay is not commit-pinned")
    require(count(report.get("runs_per_session")) == runs and runs > 0, "unexpected seed count")
    require(count(report.get("dev_survey")) > 0, "no dev survey")


def visual(group, allow_no_truth, sessions):
    data = mapping(group.get("visual"))
    n, eligible, scored = (count(data.get(k)) for k in ("sessions", "eligible", "scored"))
    require(n <= sessions and scored <= eligible, "inconsistent visual counts")
    if allow_no_truth and n == eligible == scored == 0:
        require(all(k in data and data[k] is None for k in ("median_m", "p90_m")),
                "no-truth metrics must be explicit nulls")
        return n, eligible, None
    require(n > 0 and scored > 0, "no scored visual truth")
    median, p90 = (number(data.get(k)) for k in ("median_m", "p90_m"))
    require(median <= p90, "inconsistent visual quantiles")
    return n, eligible, (median, p90)


def cohort(report, prefix, expected):
    size_key = "extra_live" if prefix else "dev_live"
    require(count(report.get(size_key)) == expected and expected > 0, "incomplete cohort")
    if prefix:
        require(count(report.get("extra_live_missing", 0)) == 0, "incomplete extra cohort")
    rows = [mapping(report.get(prefix + revision)) for revision in ("baseline", "candidate")]
    metrics = []
    for row in rows:
        share = Decimal(str(number(row.get("report_share"))))
        require(share <= 1 and share == share.quantize(Decimal(".001")), "invalid rounded coverage")
        metrics.append((share, count(row.get("jumps_gt_3m")), number(row.get("fused_pdr_ratio")),
                        visual(row, not prefix, expected)))
    (b, bj, br, bv), (c, cj, cr, cv) = metrics
    # The truth-eligible tick denominator comes from evaluating the inputs, not reporting a fix.
    require(bv[:2] == cv[:2], "visual cohort or eligible tick denominator changed")
    def visual_text(metrics):
        return "n/a (no truth)" if metrics is None else f"{metrics[0]:.2f}/{metrics[1]:.2f} m"

    detail = (f"coverage {b:.1%} -> {c:.1%}; jumps {bj} -> {cj}; "
              f"length ratio {br:.3f} -> {cr:.3f} (delta {cr-br:+.3f}, PDR not truth); "
              f"median/P90 {visual_text(bv[2])} -> {visual_text(cv[2])}")
    if bv[2] is not None:
        increases = [f"{name} +{after-before:.3g} m" for name, before, after
                     in zip(("median", "P90"), bv[2], cv[2]) if after > before]
        if increases:
            detail += "; REVIEW: error increased: " + ", ".join(increases)
    if cj > bj:
        raise Regression("more >3 m jumps; " + detail)
    # The producer rounds shares to 0.001. Use the conservative rounding intervals,
    # clipped at 0 and 1. Never turn an unknown raw 1.0 pp boundary into a pass.
    half = Decimal(".0005")
    if max(0, b - half) - min(1, c + half) > Decimal(".01"):
        raise Regression("coverage fell more than 1 pp; " + detail)
    require(min(1, b + half) - max(0, c - half) <= Decimal(".01"),
            "rounded coverage cannot certify the 1 pp limit; " + detail)
    return detail


def natural_r3(report, entries, runs):
    require(report.get("door_regression_missing") is False and count(report.get("extra_live_missing", 0)) == 0,
            "missing uniquely selected fixture or incomplete extra cohort")
    labeled = mapping(report.get("labeled_entry"))
    require(count(labeled.get("entries")) == entries and entries > 0, "unexpected entry count")
    expected = entries * runs
    results = []
    for revision in ("baseline", "candidate"):
        side = mapping(labeled.get(revision))
        matched, observed, eligible = (count(side.get(k)) for k in ("matched", "observed", "eligible"))
        require(matched <= observed <= eligible == expected, "inconsistent entry denominator")
        results.append((matched, observed))
    paired = mapping(report.get("paired_door_regression"))
    total, clear, unresolved, unseen = (count(paired.get(k))
                                       for k in ("reproduced", "cleared", "unresolved", "unobserved"))
    require(total == clear + unresolved + unseen and total > 0, "no complete reproduced plateau counts")

    # Paired clearance alone does not rule out new stalls outside the old windows.
    by_revision = []
    for revision in ("baseline", "candidate"):
        summaries = [mapping(mapping(report.get(prefix + revision)).get("visual")).get("door_regression")
                     for prefix in ("", "extra_")]
        require(sum(s is not None for s in summaries) == 1, "expected one natural fixture cohort")
        index = next(i for i, s in enumerate(summaries) if s is not None)
        summary = mapping(summaries[index])
        require(count(summary.get("runs")) == runs, "incomplete fixture runs")
        n = count(summary.get("stalls"))
        by_revision.append((index, n))
    require(by_revision[0][0] == by_revision[1][0] and by_revision[0][1] == total,
            "fixture cohort or baseline plateau counts disagree")
    remaining = by_revision[1][1]
    detail = (f"entries {results[0][0]}/{expected} -> {results[1][0]}/{expected}; "
              f"cleared {clear}/{total}, unresolved {unresolved}, unobserved {unseen}; "
              f"candidate plateaus {remaining}")
    if unresolved or remaining:
        raise Regression("stall remains; " + detail)
    require(not unseen, "unobserved candidate windows; " + detail)
    require(results[1][1] == expected, "candidate entries not all observable; " + detail)
    if results[1][0] != expected:
        raise Regression("not all natural entries matched; " + detail)
    return detail


def check(label, fn, *args):
    try:
        detail = fn(*args)
    except (Regression, Unknown) as error:
        status = "FAIL" if isinstance(error, Regression) else "UNKNOWN"
        print(f"{label}: {status}: {error}")
        return False
    print(f"{label}: PASS" + (f": {detail}" if detail else ""))
    return True


def unique_keys(pairs):
    out = {}
    for k, v in pairs:
        require(k not in out, "duplicate JSON key")
        out[k] = v
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path, help="aggregate replay JSON (not Markdown)")
    for name in ("baseline", "candidate"):
        parser.add_argument("--" + name, required=True, help="expected full commit SHA")
    parser.add_argument("--dev-live", required=True, type=int, help="expected dev live session count")
    parser.add_argument("--extra-live", required=True, type=int, help="expected extra live session count")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--entries", type=int, default=2, help="expected natural fixture transitions")
    args = parser.parse_args()
    try:
        report = mapping(json.loads(args.report.read_text(encoding="utf-8"), object_pairs_hook=unique_keys))
    except (OSError, ValueError, RecursionError):
        print("report: UNKNOWN: unavailable or invalid aggregate JSON")
        return 1
    if not check("provenance", provenance, report, args.baseline, args.candidate, args.runs):
        return 1
    return int(not all([check("office-v1 dev", cohort, report, "", args.dev_live),
                        check("office-live-extra", cohort, report, "extra_", args.extra_live),
                        check("natural R3", natural_r3, report, args.entries, args.runs)]))


if __name__ == "__main__":
    raise SystemExit(main())
