#!/usr/bin/env python3
"""Build an offline, fail-closed SurveyPathScreening snapshot (office-v1 dev surveys only)."""
import argparse
from bisect import bisect_left
import csv
import hashlib
import io
import json
import math
import os
from pathlib import Path
import re
import sys
import uuid
import zipfile
from collections import Counter

from ar_survey_grid import Grid, digest, finite
from magmap import Pose, build_segments, rot, to_map

REPO = Path(__file__).resolve().parents[1]
MANIFEST = REPO / "docs/datasets/office-v1.json"
LEAVES = ("meta.json", "quality.json", "arkit_pose.csv", "anchors.csv")


def approved_rows(manifest):
    if manifest["id"] != "office-v1" or manifest["status"] != "approved":
        raise ValueError("not the approved office split")
    excluded = {r["name"] for r in manifest["excluded"]}
    result = {}
    for row in manifest["sets"]["dev"]:
        name = row["name"]
        if row["kind"] != "survey" or name in excluded:
            continue
        if not re.fullmatch(r"ios_survey_[0-9]{8}_[0-9]{6}", name) or row["file"] != name + ".zip":
            raise ValueError("unsafe dev survey identity")
        if name.split("_")[2][4:] == "1109":
            continue
        if row["map_id"] != manifest["map"]["map_id"] or name in result:
            raise ValueError("ambiguous dev survey identity")
        result[name] = row
    if not result:
        raise ValueError("no approved dev surveys")
    return [result[k] for k in sorted(result)]


def zip_inputs(source, name):
    with zipfile.ZipFile(source) as z:
        # Archives may be flat or wrapped in one session directory. Never extract them.
        files = {}
        parents = set()
        for info in z.infolist():
            prefix, _, leaf = info.filename.rpartition("/")
            if leaf not in LEAVES or "__MACOSX" in prefix.split("/"):
                continue
            if leaf in files:
                raise ValueError("ambiguous survey archive")
            parents.add(prefix)
            files[leaf] = info
        if len(parents) > 1 or (parents and next(iter(parents)) not in ("", name)):
            raise ValueError("archive/session identity mismatch")
        return {leaf: z.read(info) for leaf, info in files.items()}


def local_inputs(root, row):
    d = root / row["name"]
    if d.resolve() != root.resolve() / row["name"]:
        raise ValueError("redirected survey directory")
    if d.is_dir():
        if any((d/f).resolve() != d.resolve()/f for f in LEAVES):
            raise ValueError("redirected survey member")
        return {f: (d/f).read_bytes() for f in LEAVES if (d/f).is_file()}
    archive = root / row["file"]
    if archive.resolve() != root.resolve() / row["file"]:
        raise ValueError("redirected survey archive")
    return zip_inputs(archive, row["name"])


def csv_rows(data):
    return list(csv.DictReader(io.StringIO(data.decode("utf-8-sig"), newline="")))


def integer(x):
    if type(x) is not int or not 0 <= x < 2**63:
        raise ValueError("invalid nonnegative integer")
    return x


def spans(raw):
    if not isinstance(raw, list):
        raise ValueError("missing interval evidence")
    result = []
    for a, b in raw:
        if integer(a) > integer(b):
            raise ValueError("reversed interval")
        result.append((a, b))
    return sorted(result)


def containing(ranges, t):
    return next((i for i, (a, b) in enumerate(ranges) if a <= t <= b), None)


def parse_poses(rows, shift):
    for r in rows:
        # magmap's Pose uses centimetres. Apply the manifest correction to AR time only.
        r["t_ms"] = integer(int(r["t_ms"]) + shift)
        for k in ("x_m", "z_m"):
            finite(float(r[k]))
    p = Pose(rows)
    if any(b <= a for a, b in zip(p.t, p.t[1:])):
        raise ValueError("nonmonotonic recording")
    return p


def parse_anchors(data):
    rows = csv_rows(data)
    if any(r["kind"] == "align" or any(word in r.get("note", "") for word in
           ("罗盘", "自动起点", "视觉重定位")) for r in rows):
        raise ValueError("inferred anchor")
    anchors = [dict(t=integer(int(r["t_ms"])), kind=r["kind"],
                    p=tuple(finite(float(r[k])) for k in ("map_x_cm", "map_y_cm")),
                    a=tuple(finite(float(r[k])) for k in ("ar_x_cm", "ar_z_cm")),
                    heading=finite(float(r["heading_rad"])) if r.get("heading_rad") else None)
               for r in rows]
    if not anchors or any(a["t"] > b["t"] for a, b in zip(anchors, anchors[1:])):
        raise ValueError("unordered or absent anchors")
    return anchors


def usable_heading(anchor, pose, next_anchor):
    """magmap infers orientation at 1.5 m. Don't let an outage supply that displacement."""
    start = pose.at(anchor["t"])
    if not start or not start[2]:
        return False
    i = bisect_left(pose.t, anchor["t"])
    for j in range(i, len(pose.t)):
        if (pose.t[j] >= next_anchor or pose.state[j] != 2 or pose.t[j] - pose.t[j-1] > 200
                or math.hypot(pose.x[j]-pose.x[j-1], pose.z[j]-pose.z[j-1]) > 100):
            return False
        if math.hypot(pose.x[j]-start[0], pose.z[j]-start[1]) >= 150:
            return True
    return False


def fragments(row, files, pose, grid, quality, review, start, end):
    anchors = parse_anchors(files["anchors.csv"])
    truth_times = [a["t"] for a in anchors if a["kind"] in ("start", "reanchor")]
    if len(set(truth_times)) != len(truth_times):
        raise ValueError("ambiguous anchors")
    anchors = [a for a in anchors if a["kind"] != "heading" or
               usable_heading(a, pose, next((t for t in truth_times if t > a["t"]), math.inf))]
    base = build_segments(anchors, pose, {"warnings": []})
    kept, bias = spans(review["retainedMs"]), spans(review["biasValidMs"])
    dropped = spans(quality["droppedSpansMs"])
    edits = row["registration_segments"]
    # Half-open registration intervals disambiguate shared boundaries. Never pick among overlaps.
    previous_end = 0
    for e in edits:
        a, b = integer(e["t0Ms"]), integer(e["t1Ms"])
        if not previous_end <= a < b:
            raise ValueError("ambiguous registration intervals")
        previous_end = b
    runs, cuts = [], Counter()
    prev = last_key = None
    reset_at = -1
    for i, t in enumerate(pose.t):
        if i and math.hypot(pose.x[i]-pose.x[i-1], pose.z[i]-pose.z[i-1]) > 100:
            reset_at = t  # Wait for a newly reviewed alignment after a discontinuity.
        bi = containing(bias, t)
        ki = containing(kept, t)
        ai = next((j for j, s in reversed(list(enumerate(base))) if s["t0"] <= t <= s["t1"]), None)
        ei = next((j for j, e in enumerate(edits) if e["t0Ms"] <= t < e["t1Ms"]), None)
        reason = None
        if not start <= t <= end or ki is None:
            reason = "notRetained"
        elif pose.state[i] != 2:
            reason = "arNotNormal"
        elif bi is None:
            reason = "biasUnverified"
        elif containing(dropped, t) is not None:
            reason = "qualityDrop"
        elif ai is None or "bad" in base[ai] or ei is None:
            reason = "noRegistration"
        elif reset_at >= 0 and min(kept[ki][0], base[ai]["t0"]) < reset_at:
            reason = "resetWithoutNewAnchor"
        else:
            e = edits[ei]
            if (e.get("deleted") is not False or e.get("grade") not in ("green", "gray", "flat")
                    or e.get("likelyWrong", False) is not False):
                reason = "editedOut"
            else:
                x, y = to_map(base[ai], (pose.x[i], pose.z[i]), t)
                px, py, deg, dx, dy = (finite(e[k]) for k in ("pivotX", "pivotY", "rotDeg", "dx", "dy"))
                rx, ry = rot((x-px, y-py), math.radians(deg))
                point = (px+rx+dx, py+ry+dy)
                cell = grid.hit(point)
                if cell is None:
                    reason = "outsideTarget"
        if reason:
            cuts[reason] += 1
            last_key = None
            continue
        key = ai, ei, ki, bi, cell
        if (key != last_key or t - pose.t[i-1] > 200 or not grid.clear(prev, point)
                or any(pose.t[i-1] < a <= t for a, _ in dropped)):
            runs.append(dict(segmentID=f"{row['name']}@{e['t0Ms']}", segmentIndex=ei,
                             anchorMs=base[ai]["t0"], cell=cell,
                             firstPoseRow=i, points=[]))
        runs[-1]["points"].append([t, *point])
        prev, last_key = point, key
    return runs, dict(cuts)


def summarize(row, files, grid, review):
    name = row["name"]
    source = digest([row, {f: hashlib.sha256(v).hexdigest() for f, v in files.items()}])
    audit = dict(walkID=name, sourceID=source, editID=digest(row.get("registration_segments")),
                 reviewID=digest(review) if review is not None else None,
                 normalFrames=None, totalFrames=None, fragments=[], reasons=[])
    reasons = audit["reasons"]
    s = dict(walkID=name, grid=None, capturedAtMs=None, score=None, normalShare=None,
             kept=None, excluded=None, coveredCells=[], supersedes=[])
    meta = json.loads(files.get("meta.json", b"{}"))
    q = json.loads(files.get("quality.json", b"{}"))
    if not isinstance(meta, dict) or not isinstance(q, dict):
        raise ValueError("invalid survey metadata")
    audit.update(recordedGeometryVersion=meta.get("map_geometry_version"),
                 deviceKept=q.get("kept"), registrationCount=len(row.get("registration_segments", [])))
    if "survey" not in meta or "purpose" not in meta:
        reasons.append("surveyPurposeUnknown")
        return s, audit
    rw = meta.get("rewalk", {})
    if (meta.get("survey") is not True or meta.get("purpose") != "build" or meta.get("live", False) is not False
            or not isinstance(rw, dict) or ("rewalk" in meta and rw.get("walk_kind") not in ("base", "evidence"))
            or rw.get("recording_issue") or meta.get("in_progress", False) is not False):
        s["excluded"] = True
        reasons.append("notFinishedBuildSurvey")
        return s, audit
    if rw:
        audit["rewalk"] = {k: rw.get(k) for k in ("plan_id", "walk_id", "walk_kind", "direction")}
        if rw.get("annotation_saved") is not True:
            reasons.append("unfinishedRewalk")
    if meta.get("mag_pollution") is True:
        reasons.append("magneticPollution")
    start, end = meta.get("start_ms"), meta.get("end_ms")
    if type(start) is int and type(end) is int and 0 <= start < end < 2**63:
        s["capturedAtMs"] = start
    else:
        reasons.append("noRecordingInterval")
    if (meta.get("map_id") == grid.key["mapID"] and meta.get("map_geometry_version") == grid.version
            and meta.get("map_frame_id") == grid.frame and meta.get("map_origin_offset_cm") == grid.origin):
        s["grid"] = grid.key
    else:
        reasons.append("unverifiedGrid")
    if row["reference"] != "survey_anchor_registered" or not row.get("registration_segments"):
        reasons.append("notRegistered")
        s["kept"] = False
    if type(q.get("score")) is int and 0 <= q["score"] <= 100 and meta.get("quality_score", q["score"]) == q["score"]:
        s["score"] = q["score"]
    else:
        reasons.append("unknownScore")
    if q.get("kept") is False or meta.get("quality_kept") is False:
        s["kept"] = False
        reasons.append("deviceRejected")
    elif q.get("kept") is not True or meta.get("quality_kept", True) is not True:
        reasons.append("deviceVerdictUnknown")
    try:
        pose_rows = csv_rows(files["arkit_pose.csv"])
        states = [int(r["tracking"]) for r in pose_rows]
        if not states or any(v not in (0, 1, 2) for v in states):
            raise ValueError("unverifiable tracking column")
        audit.update(normalFrames=states.count(2), totalFrames=len(states))
        s["normalShare"] = audit["normalFrames"] / audit["totalFrames"]
        if row.get("arkit_time_shift_s") is None:
            reasons.append("unknownARClock")
        else:
            shift = round(1000 * finite(row["arkit_time_shift_s"]))
            audit["shiftMs"] = shift
            pose = parse_poses(pose_rows, shift)
    except (KeyError, TypeError, ValueError, OverflowError):
        reasons.append("unverifiablePoses")

    if review is None:
        reasons.append("noDevBuildOrBiasReview")
    elif (review.get("walkID") != name or review.get("sourceID") != source
          or review.get("gridID") != grid.key["gridID"] or not isinstance(review.get("buildID"), str)
          or not review["buildID"].strip()):
        reasons.append("staleReview")
    else:
        audit["buildID"] = review["buildID"]
        if review.get("kept") is not True:
            reasons.append("buildRejectedOrUnknown")
            if review.get("kept") is False:
                s["kept"] = False
        if review.get("excluded") is not False:
            reasons.append("excludedOrUnknown")
        s["excluded"] = review.get("excluded") if type(review.get("excluded")) is bool else None
        if review.get("independentAnchors") is not True:
            reasons.append("noIndependentAnchors")
        if not isinstance(review.get("biasEvidenceID"), str) or not review["biasEvidenceID"].strip():
            reasons.append("noBiasEvidence")
        else:
            audit["biasEvidenceID"] = review["biasEvidenceID"]
    if not reasons:
        try:
            runs, cuts = fragments(row, files, pose, grid, q, review, start, end)
        except (KeyError, ValueError, TypeError, OverflowError):
            reasons.append("unverifiableSegments")
        else:
            s.update(kept=True, coveredCells=sorted({run["cell"] for run in runs}))
            audit.update(fragments=runs, cutFrames=cuts)
    return s, audit


def generate(manifest, grid, read, reviews, now, age):
    integer(now)
    integer(age)
    rows = approved_rows(manifest)
    summaries, audit = [], []
    support = Counter()
    for row in rows:
        name = row["name"]
        files = read(row)
        if not files:
            raise ValueError("missing dev survey source")
        s, a = summarize(row, files, grid, reviews.get(name))
        audit.append(a)
        if s["normalShare"] is None:
            continue  # Cannot reconstruct the denominator; audit only.
        summaries.append(s)
        # v1 emits one summary per approved ID and no supersession (not inferred).
        if (s["kept"] is True and s["excluded"] is False and s["grid"] == grid.key and
                s["score"] is not None and s["score"] >= 80 and s["normalShare"] >= .80 and
                s["capturedAtMs"] is not None and 0 <= now - s["capturedAtMs"] <= age):
            support.update(s["coveredCells"])
    counts = Counter(support[k] for k in grid.targets)
    coverage = dict(uncovered=counts[0], thin=counts[1]+counts[2],
                    coveredWell=sum(v for k, v in counts.items() if k >= 3))
    return dict(schemaVersion=1, datasetID=manifest["id"], manifestID=digest(rows), grid=grid.key,
                layout=grid.layout, targetCells=sorted(grid.targets), summaries=summaries, audit=audit,
                thresholds=dict(minimumScore=80, minimumNormalShare=.8, wellWalks=3),
                nowMs=now, maxAgeMs=age, coverage=coverage if summaries else None)


def publish(out_dir, snapshot):
    out_dir = out_dir.resolve()
    if out_dir == REPO or REPO in out_dir.parents:
        raise ValueError("survey snapshots must be outside the repository")
    if snapshot["coverage"] is None:
        raise ValueError("no verifiable survey denominators; not publishing an empty coverage map")
    out_dir.mkdir(parents=True, exist_ok=True)
    dest = out_dir / "survey-path-snapshot.json"
    tmp = out_dir / (".survey-" + uuid.uuid4().hex + ".tmp")
    try:
        tmp.write_bytes((json.dumps(snapshot, sort_keys=True, separators=(",", ":"), allow_nan=False)
                         + "\n").encode("utf-8"))
        os.replace(tmp, dest)
    finally:
        tmp.unlink(missing_ok=True)
    return dest


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--sessions", required=True, type=Path, help="directory of approved named ZIPs or session directories")
    ap.add_argument("--map", required=True, type=Path, help="local floor plan map_<approved map id>.json (not a package)")
    ap.add_argument("--reviews", type=Path, help="optional trusted offline dev evidence directory, <walkID>.json")
    ap.add_argument("--out", required=True, type=Path)
    ap.add_argument("--now-ms", required=True, type=int)
    ap.add_argument("--max-age-ms", required=True, type=int)
    args = ap.parse_args()
    manifest = json.loads(MANIFEST.read_bytes())
    map_id = manifest["map"]["map_id"]
    if args.map.name != "map_" + map_id + ".json":
        ap.error("expected the approved office floor plan")
    grid = Grid(json.loads(args.map.read_bytes()), map_id)
    reviews = {}
    if args.reviews:
        if not args.reviews.is_dir():
            ap.error("review directory unavailable")
        for row in approved_rows(manifest):
            path = args.reviews / (row["name"] + ".json")
            if path.is_file():
                reviews[row["name"]] = json.loads(path.read_bytes())
    snap = generate(manifest, grid, lambda r: local_inputs(args.sessions, r), reviews, args.now_ms, args.max_age_ms)
    print(publish(args.out, snap), json.dumps(snap["coverage"]))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, zipfile.BadZipFile) as e:
        # A conversion exception may contain raw CSV. Keep session contents out of terminal logs.
        sys.exit(f"Snapshot not published ({type(e).__name__}); check local input files and v1 schema.")
