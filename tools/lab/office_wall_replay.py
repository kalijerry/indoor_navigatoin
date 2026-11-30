#!/usr/bin/env python3
"""Paired, camera-off office-v1 dev replay; only aggregate metrics leave the temp directory."""
import argparse
import csv
import io
import json
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import zipfile


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def download_dev(root):
    base = os.environ.get("HPASS_URL", "").rstrip("/")
    token = os.environ.get("HPASS_KEY", "")
    if urllib.parse.urlsplit(base).scheme != "https" or not token:
        raise ValueError("Set HPASS_URL (HTTPS) and HPASS_KEY in the environment.")
    opener = urllib.request.build_opener(NoRedirect())

    def get(path):
        req = urllib.request.Request(base + path, headers={
            "Authorization": "Bearer " + token, "User-Agent": "HPASS-Office-Replay/1.0"})
        try:
            with opener.open(req, timeout=60) as response:
                if response.status != 200:
                    raise ValueError(f"Dataset endpoint returned HTTP {response.status}")
                return response.read()
        except urllib.error.HTTPError as exc:
            raise ValueError(f"Dataset endpoint returned HTTP {exc.code}") from None
        except (urllib.error.URLError, TimeoutError) as exc:
            raise ValueError(f"Dataset endpoint unavailable ({type(exc).__name__})") from None

    dataset = json.loads(get("/api/datasets"))
    if dataset.get("id") != "office-v1":
        raise ValueError("The server did not return office-v1.")
    map_id = dataset["map"]["map_id"]
    map_path = root / "map.json"
    map_path.write_bytes(get("/api/maps/" + urllib.parse.quote(map_id, safe="")))
    survey, live = [], []
    for row in dataset["sets"]["dev"]:
        if row["map_id"] != map_id:
            continue
        kind, name, file = row["kind"], row["name"], row["file"]
        if kind != "live" and not (kind == "survey" and row["reference"] == "survey_anchor_registered"):
            continue
        if not re.fullmatch(r"[A-Za-z0-9_-]+", name) or file != name + ".zip":
            raise ValueError("Unexpected dev session name.")
        dst = root / name
        dst.mkdir()
        # No visual data enters the live replay; the loader expects an ARKit CSV, so provide only its header.
        allow = {"imu.csv", "mag_raw.csv", "meta.json"}
        if kind == "survey":
            allow |= {"arkit_pose.csv", "anchors.csv", "quality.json", "heading.csv", "ble.csv",
                      "signs.csv", "marks.csv", "device.csv", "depth_lateral.csv", "baro.csv", "pedometer.csv"}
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
            raise ValueError(f"A {kind} archive is missing replay inputs.")
        (survey if kind == "survey" else live).append(dst)
    if not survey or not live:
        raise ValueError("No eligible dev survey or live sessions.")
    return map_path, survey, live


def aggregate(path, expected):
    tracks = {}
    with path.open(newline="", encoding="utf-8") as stream:
        for row in csv.DictReader(stream):
            if row["ref_x"] or row["ref_y"]:
                raise ValueError("Unexpected reference data in no-reference replay.")
            key = (row["session"], int(row["run"]))
            pdr = (float(row["odo_x"]), float(row["odo_y"]))
            shown = (float(row["est_x"]), float(row["est_y"])) if row["converged"] == "1" else None
            tracks.setdefault(key, []).append((pdr, shown))
    if tracks.keys() != expected:
        raise ValueError(f"Incomplete replay: got {len(tracks)} tracks, expected {len(expected)}.")
    jumps, reported, ticks, tracks_with_fix = 0, 0, 0, 0
    fused_cm, paired_pdr_cm, all_pdr_cm = 0., 0., 0.
    for rows in tracks.values():
        odometry = [p for p, _ in rows]
        points = [(i, p) for i, (_, p) in enumerate(rows) if p is not None]
        ticks += len(rows)
        reported += len(points)
        tracks_with_fix += bool(points)
        all_pdr_cm += sum(math.dist(a, b) for a, b in zip(odometry, odometry[1:]))
        # Reappearing at a different location also counts as a jump from the last displayed point.
        for (i, a), (j, b) in zip(points, points[1:]):
            distance = math.dist(a, b)
            jumps += distance > 300
            fused_cm += distance
            paired_pdr_cm += sum(math.dist(odometry[k], odometry[k + 1]) for k in range(i, j))
    return {"jumps_gt_3m": jumps, "fused_m": round(fused_cm / 100, 2),
            "pdr_matched_m": round(paired_pdr_cm / 100, 2), "pdr_all_m": round(all_pdr_cm / 100, 2),
            "fused_pdr_ratio": round(fused_cm / paired_pdr_cm, 3) if paired_pdr_cm else None,
            "report_share": round(reported / ticks, 3), "tracks_with_fix": tracks_with_fix}


def source_tree(ref, repo, dst):
    # Only tracked package files; no branch changes, raw data or build state copied from the repo.
    archive_bytes = subprocess.check_output(
        ["git", "archive", "--format=zip", ref, "ios/HPASSKit"], cwd=repo)
    with zipfile.ZipFile(io.BytesIO(archive_bytes)) as archive:
        archive.extractall(dst)
    return dst / "ios/HPASSKit"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", default="origin/main", help="Pin the pre-change commit for comparisons.")
    parser.add_argument("--candidate", default="HEAD")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--prepare-only", action="store_true", help="Check access to every dev input without compiling Swift.")
    args = parser.parse_args()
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
        map_path, survey, live = download_dev(root)
        result = {"dataset": "office-v1", "dev_survey": len(survey), "dev_live": len(live)}
        if not args.prepare_only:
            candidate = source_tree(args.candidate, repo, root / "candidate")
            baseline = source_tree(args.baseline, repo, root / "baseline")
            # Use the identical no-reference output adapter on both engines; no algorithm/profile overlay.
            for adapter in ("Sources/hpass-eval/main.swift", "Sources/HPASSKit/Eval/SessionEvaluator.swift"):
                shutil.copyfile(candidate / adapter, baseline / adapter)
            expected = {(p.name, run) for p in live for run in range(1, args.runs + 1)}
            env = {k: v for k, v in os.environ.items() if k not in {"HPASS_URL", "HPASS_KEY"}}
            env["SWIFT_DETERMINISTIC_HASHING"] = "1"
            result["runs_per_session"] = args.runs
            for name, package in (("baseline", baseline), ("candidate", candidate)):
                track = root / (name + ".csv")
                result[name + "_commit"] = subprocess.check_output(
                    ["git", "rev-parse", args.baseline if name == "baseline" else args.candidate], cwd=repo, text=True
                ).strip()
                with (root / (name + ".log")).open("w", encoding="utf-8") as log:
                    process = subprocess.run([swift, "run", "-c", "release", "--package-path", str(package),
                        "hpass-eval", "--map", str(map_path), "--build", ",".join(map(str, survey)),
                        "--test", ",".join(map(str, live)), "--map-build", "production", "--motion", "pdr-imu",
                        "--no-reference", "--no-ble", "--rooms", "--carry-motion", "--runs", str(args.runs),
                        "--odo-out", str(track)], env=env, stdout=log, stderr=subprocess.STDOUT)
                    if process.returncode:
                        raise ValueError(f"{name} hpass-eval failed (exit {process.returncode}); rerun Swift to diagnose.")
                result[name] = aggregate(track, expected)
        print(json.dumps(result, indent=2))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        # Don't emit full request / archive / subprocess exceptions with private data.
        raise SystemExit(str(error) if type(error) is ValueError else type(error).__name__) from None
