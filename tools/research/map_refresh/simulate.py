#!/usr/bin/env python3
"""Read-only, paired office-v1 dev study: fixed survey split and local vertical-field perturbation.

No map, session contents, addresses or credentials are emitted. The synthetic smoke test
has no data or network dependency. Run from any directory; requires only the standard library.
"""
import argparse
import bisect
import csv
import hashlib
import io
import json
import math
import os
from pathlib import Path
import re
import statistics
import sys
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from collections import Counter, defaultdict

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools"))
import magmap

CELL_CM = 100
MIN_SESSIONS = 3
CONFIDENCE_PROXY = 0.95  # registered survey placement; not a measured tracking posterior
SHIFT_UT = 12.0


class StudyError(Exception):
    """Only non-sensitive messages may escape the input adapter."""


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None  # never forward the private bearer token to another destination


def approved_rows():
    manifest = json.loads((ROOT / "docs/datasets/office-v1.json").read_text(encoding="utf-8"))
    if manifest["id"] != "office-v1" or manifest["status"] != "approved":
        raise StudyError("Expected the approved office-v1 manifest.")
    rows = sorted((r for r in manifest["sets"]["dev"] if r["kind"] == "survey"
                   and r["map_id"] == manifest["map"]["map_id"]
                   and r["reference"] == "survey_anchor_registered"), key=lambda r: r["name"])
    if len(rows) != 7 or len({r["name"] for r in rows}) != 7:
        raise StudyError("Frozen experiment expects seven different registered dev surveys.")
    for r in rows:
        if (not re.fullmatch(r"ios_survey_20261112_\d{6}", r["name"])
                or r["file"] != r["name"] + ".zip"):
            raise StudyError("Unexpected survey date or file; do not request it.")
    return rows


def office_zip_reader():
    base = os.environ.get("HPASS_URL", "").rstrip("/")
    token = os.environ.get("HPASS_KEY", "")
    if not base or not token:
        raise StudyError("Office access requires HPASS_URL and HPASS_KEY; ask the dataset owner.")
    if "://" not in base:
        base = "https://" + base
    url = urllib.parse.urlsplit(base)
    if url.scheme != "https" or not url.hostname or url.username is not None or url.query or url.fragment:
        raise StudyError("Invalid HTTPS dataset configuration.")
    opener = urllib.request.build_opener(NoRedirect())

    def get(row):
        request = urllib.request.Request(base + "/api/sessions/" + row["file"],
                                         headers={"Authorization": "Bearer " + token,
                                                  "User-Agent": "HPASS-Office-Replay/1.0"})
        try:
            with opener.open(request, timeout=60) as response:
                return response.read()
        except urllib.error.HTTPError as exc:
            raise StudyError(f"Survey GET failed (HTTP {exc.code}).") from None
        except (OSError, ValueError):
            raise StudyError("Survey GET failed; check data access.") from None

    return get


def rows_from(archive, prefix, leaf, fingerprints=None):
    """Read an allowed member in memory (never extract an archive to disk)."""
    names = [n for n in archive.namelist() if n.split("/")[-1] == leaf]
    if names != [prefix + "/" + leaf]:
        raise StudyError(f"Missing or misidentified {leaf} member.")
    with archive.open(names[0]) as raw:
        if leaf.endswith(".json"):
            return json.load(raw)
        data = raw.read()
    if fingerprints is not None:
        signature = (leaf, hashlib.sha256(data).digest())
        if signature in fingerprints:
            raise StudyError("Duplicate sensor stream; refusing to count a repackaged walk.")
        fingerprints.add(signature)
    with io.TextIOWrapper(io.BytesIO(data), encoding="utf-8-sig", newline="") as text:
        return list(csv.DictReader(text))


def nearest(times, t):
    i = bisect.bisect_left(times, t)
    if i == len(times) or (i and t - times[i - 1] <= times[i] - t):
        return i - 1
    return i


def survey(blob, row, fingerprints=None):
    """Place measured total/vertical/horizontal (not vector map X/Y/up) at registered survey cells."""
    with zipfile.ZipFile(io.BytesIO(blob)) as archive:
        name = row["name"]
        meta, quality = (rows_from(archive, name, f) for f in ("meta.json", "quality.json"))
        if meta.get("map_id") != row["map_id"] or meta.get("survey") is not True or not quality.get("kept"):
            raise StudyError("Survey identity/quality check failed.")
        marks = rows_from(archive, name, "anchors.csv")
        poses, imu, raw = (rows_from(archive, name, f, fingerprints) for f in
                           ("arkit_pose.csv", "imu.csv", "mag_raw.csv"))
    width, height = float(meta["map_width_cm"]), float(meta["map_height_cm"])
    cols = math.ceil(width / CELL_CM)
    pose = magmap.Pose(poses)
    pose.t = [t + round(1000 * row["arkit_time_shift_s"]) for t in pose.t]
    anchors = [{"t": int(a["t_ms"]), "kind": a["kind"],
                "p": (float(a["map_x_cm"]), float(a["map_y_cm"])),
                "a": (float(a["ar_x_cm"]), float(a["ar_z_cm"])),
                "heading": float(a["heading_rad"]) if a.get("heading_rad") else None}
               for a in sorted(marks, key=lambda a: int(a["t_ms"]))]
    # The archived arkit_frame is a textual coordinate convention, not numeric
    # coefficients. Restore heading and surveyed origins from the time-aligned anchors.
    segments = magmap.build_segments(anchors, pose, {"warnings": []})
    starts = [s["t0"] for s in segments]
    registrations = [s for s in row["registration_segments"]
                     if not s.get("deleted") and s.get("grade") in ("green", "yellow")]
    # Estimate one constant device-frame hard-iron offset, retaining real within-session variation.
    raw.sort(key=lambda r: int(r["t_ms"]))
    times = [int(r["t_ms"]) for r in raw]
    if not times:
        raise StudyError("Missing raw magnetometer.")
    fields = [tuple(float(r[k]) for k in ("mx", "my", "mz")) for r in raw]
    pairs = []
    for m in imu:
        t = int(m["t_ms"])
        k = nearest(times, t)
        if abs(times[k] - t) <= 25:
            pairs.append((t, fields[k], m))
    if len(pairs) < 50:
        raise StudyError("Insufficient synchronized raw/IMU pairs.")
    bias = [statistics.median(b[i] - float(m[key]) for _, b, m in pairs)
            for i, key in enumerate(("mx", "my", "mz"))]
    by_cell = defaultdict(list)
    drops = quality.get("droppedSpansMs", [])
    last = -math.inf
    for t, b, m in pairs:
        if t - last < 50 or any(lo <= t <= hi for lo, hi in drops):
            continue
        last = t
        i = bisect.bisect_right(starts, t) - 1
        if i < 0:
            continue
        s = segments[i]
        reg = next((r for r in registrations if r["t0Ms"] <= t <= r["t1Ms"]), None)
        if reg is None or s.get("bad") or t > s["t1"]:
            continue
        p, prev = pose.at(t), pose.at(t - 500)
        if not (p and p[2] and prev and prev[2]) or math.dist(p[:2], prev[:2]) < 15:
            continue
        if s["tail"] and pose.path_at(t) - pose.path_at(s["t0"]) > magmap.TAIL_MAX_CM:
            continue
        x, y = magmap.to_map(s, p[:2], t)
        px, py = reg["pivotX"], reg["pivotY"]
        x, y = magmap.rot((x - px, y - py), math.radians(reg["rotDeg"]))
        x, y = x + px + reg["dx"], y + py + reg["dy"]
        if not (0 <= x < width and 0 <= y < height):
            continue
        if not all(m.get(k) for k in ("gvx", "gvy", "gvz")):
            continue
        up = tuple(float(m[k]) for k in ("gvx", "gvy", "gvz"))
        g = math.hypot(*up)
        v = tuple(bi - di for bi, di in zip(b, bias))
        total = math.hypot(*v)
        if not (5 < g < 15 and 10 <= total <= 100):
            continue
        vertical = sum(ui * vi for ui, vi in zip(up, v)) / g
        horizontal = math.sqrt(max(0, total * total - vertical * vertical))
        key = int(y // CELL_CM) * cols + int(x // CELL_CM)
        by_cell[key].append((total, vertical, horizontal))
    return (width, height), dict(by_cell)


def smoke_inputs():
    """Seven generated walks on a 6 x 3 grid; no office data or localization claim."""
    walks = []
    for session in range(7):
        cells = {}
        for k in range(18):
            observations = []
            for j in range(8):
                z, h = 38 + 0.1 * (k + j + session % 2), 21 + 0.1 * (k + session % 3)
                observations.append((math.hypot(z, h), z, h))
            cells[k] = observations
        walks.append(cells)
    return (600, 300), walks, "synthetic-smoke-v1"


def office_inputs(zip_dir):
    rows = approved_rows()
    get = (lambda row: (zip_dir / row["file"]).read_bytes()) if zip_dir else office_zip_reader()
    walks, dims, digest, seen, fingerprints = [], None, hashlib.sha256(), set(), set()
    for r in rows:
        blob = get(r)
        signature = hashlib.sha256(blob).digest()
        if signature in seen:
            raise StudyError("Duplicate survey archive; refusing to count it as an independent walk.")
        seen.add(signature)
        digest.update(signature)
        size, cells = survey(blob, r, fingerprints)
        if not cells or dims is not None and size != dims:
            raise StudyError("Inconsistent floor geometry or no eligible survey samples.")
        dims = size
        walks.append(cells)
    return dims, walks, digest.hexdigest()


def make_map(walks):
    """An observed-cell-only magField-shaped baseline; no interpolation of unvisited cells."""
    samples = defaultdict(list)
    for w in walks:
        for k, vs in w.items():
            samples[k].extend(vs)
    return {k: {"mean_ut": [statistics.mean(a) for a in zip(*vs)],
                "sigma_ut": [max(0.5, statistics.stdev(a)) for a in zip(*vs)]}
            for k, vs in samples.items() if len(vs) >= 5}


def patch_cells(eligible, mapped, cols, rows):
    """Pick a 2x2 window using coverage alone, never field values or detector results.

    This deliberately tests an observable region. Report ineligible positives separately.
    """
    options = []
    for y in range(rows - 1):
        for x in range(cols - 1):
            top = y * cols + x
            window = {top, top + 1, top + cols, top + cols + 1}
            options.append((len(window & eligible), -top, window & mapped))
    if not options or not eligible:
        raise StudyError("No observable 2x2 test region at the fixed session threshold.")
    return max(options, key=lambda v: v[:2])[2]


def simulate(dimensions, walks):
    from aggregator import aggregate

    baseline = make_map(walks[:3])
    # Require at least three valid observations before a session can vote in a cell.
    visits = [{k: v for k, v in walk.items() if k in baseline and len(v) >= 3}
              for walk in walks[3:]]
    support = Counter(k for walk in visits for k in walk)
    eligible = {k for k, count in support.items() if count >= MIN_SESSIONS}
    width, height = dimensions
    changed = patch_cells(eligible, set(baseline), math.ceil(width / CELL_CM), math.ceil(height / CELL_CM))

    def run(shift, prefix):
        observations = []
        for session, walk in enumerate(visits[:prefix]):
            for k, vs in walk.items():
                ref = baseline[k]["mean_ut"]
                for total, vertical, horizontal in vs:
                    if k in changed and shift:
                        vertical += shift  # Physical perturbation: leave the horizontal field unchanged.
                        total = math.hypot(vertical, horizontal)
                    diff = [a - b for a, b in zip((total, vertical, horizontal), ref)]
                    observations.append({"cell_id": k, "residual_ut": diff, "confidence": CONFIDENCE_PROXY,
                                         "session_id": f"study-{session}", "device_bias": False})
        answer = aggregate(baseline, observations, min_sessions=MIN_SESSIONS, frame="invariant_features")
        proposed = {p["cell_id"] for p in answer["candidates"]}
        if not proposed <= eligible:
            raise StudyError("Aggregator returned a cell without quorum.")
        admitted = {s["cell_id"] for s in answer["stats"] if s["n_sessions"] >= MIN_SESSIONS}
        status = Counter(s["status"] for s in answer["stats"] if s["cell_id"] in changed & admitted)
        return proposed, dict(status), admitted

    prefix_report = []
    first_hit = None
    for prefix in range(1, len(visits) + 1):
        blank, blank_status, _ = run(0, prefix)
        injected, injected_status, admitted = run(SHIFT_UT, prefix)
        new_hits = len((injected - blank) & changed)
        if new_hits and first_hit is None:
            first_hit = prefix
        prefix_report.append({"sessions_seen": prefix, "eligible_cells": len(admitted),
                              "changed_eligible": len(admitted & changed), "blank_candidates": len(blank),
                              "injected_candidates": len(injected), "tp": len(injected & changed),
                              "new_tp_vs_blank": new_hits})
    tp, fp = injected & changed, injected - changed
    truth, stable = eligible & changed, eligible - changed
    ratio = lambda n, d: round(n / d, 4) if d else None
    return {
        "cell_cm": CELL_CM, "frame": "invariant_features", "session_split": [3, 4],
        "min_sessions": MIN_SESSIONS, "proxy_confidence": CONFIDENCE_PROXY,
        "vertical_injection_ut": SHIFT_UT,
        "prefixes": prefix_report, "first_new_hit_after_sessions": first_hit,
        "map_cells": len(baseline), "observed_cells": len(support), "eligible_cells": len(eligible),
        "coverage_by_sessions": {i: sum(support[k] == i for k in baseline) for i in range(5)},
        "changed_mapped": len(changed), "changed_eligible": len(truth), "stable_eligible": len(stable),
        "blank": {"candidates": len(blank), "candidate_rate_eligible": ratio(len(blank), len(eligible)),
                  "changed_region_status": blank_status},
        "injected": {"candidates": len(injected), "tp": len(tp), "fp": len(fp),
                     "changed_region_status": injected_status,
                     "fn_eligible": len(truth - tp), "tn_eligible": len(stable - fp),
                     "recall_eligible": ratio(len(tp), len(truth)),
                     "recall_all_mapped_changed": ratio(len(tp), len(changed)),
                     "precision": ratio(len(tp), len(injected)), "fpr_eligible": ratio(len(fp), len(stable))},
        "paired": {"new_injected_candidates": len((injected - blank) & changed),
                   "already_candidates_in_region": len(blank & changed),
                   "stable_decisions_changed": len((injected ^ blank) - changed)}
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", choices=("synthetic", "office"), default="synthetic")
    parser.add_argument("--zip-dir", type=Path,
                        help="Read only the seven allowlisted office survey ZIPs in this private directory.")
    args = parser.parse_args()
    if args.zip_dir and args.source != "office":
        parser.error("--zip-dir requires --source office")
    try:
        inputs = office_inputs(args.zip_dir) if args.source == "office" else smoke_inputs()
        dims, walks, digest = inputs
        result = simulate(dims, walks)
    except StudyError as exc:
        parser.exit(2, f"Study not run: {exc}\n")
    except (OSError, ValueError, KeyError, TypeError, zipfile.BadZipFile):
        # Includes malformed private URLs/archives; never print the exception or raw field contents.
        parser.exit(2, "Study not run: invalid or unavailable survey inputs.\n")
    result.update(source=args.source, input_fingerprint=digest)
    print(json.dumps(result, sort_keys=True, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()
