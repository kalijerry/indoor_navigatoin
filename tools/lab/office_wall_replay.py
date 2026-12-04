#!/usr/bin/env python3
"""Paired, camera-off office-v1 dev replay; only aggregate metrics leave the temp directory."""
import argparse
from collections import Counter
import csv
import io
import json
import math
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import zipfile

from replay_dispatch import ReplayCommand, ReplayDispatchError, dispatch_replay_commands


HEADING = "### Office-v1 paired replay (camera off; report only)"
PRIVATE_ENV = {"HPASS_URL", "HPASS_KEY"}
REPLAY_JUMP_REASONS = {"cluster_switch", "challenger_relocation", "recovery_after_lost",
                       "reacquisition", "coast_reanchor", "wall_stall_reanchor", "wall_stall_sidestep"}


class ReplayError(Exception):
    """A diagnostic safe to print without exposing request or session contents."""


class DatasetAccessDenied(ReplayError):
    pass


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def download_dev(root, extra_live=()):
    base = os.environ.get("HPASS_URL", "").rstrip("/")
    token = os.environ.get("HPASS_KEY", "")
    if not base or not token:
        raise DatasetAccessDenied("Set HPASS_URL (HTTPS) and HPASS_KEY in the environment.")
    if "://" not in base:
        base = "https://" + base
    parsed = urllib.parse.urlsplit(base)
    if parsed.scheme != "https" or not parsed.hostname or parsed.username is not None:
        raise ReplayError("HPASS_URL must be an HTTPS server address.")
    opener = urllib.request.build_opener(NoRedirect())

    def get(path):
        req = urllib.request.Request(base + path, headers={
            "Authorization": "Bearer " + token, "User-Agent": "HPASS-Office-Replay/1.0"})
        try:
            with opener.open(req, timeout=60) as response:
                if response.status != 200:
                    raise ReplayError(f"Dataset endpoint returned HTTP {response.status}")
                return response.read()
        except urllib.error.HTTPError as exc:
            if exc.code in (401, 403):
                raise DatasetAccessDenied(f"Dataset endpoint returned HTTP {exc.code}") from None
            raise ReplayError(f"Dataset endpoint returned HTTP {exc.code}") from None
        except (urllib.error.URLError, TimeoutError) as exc:
            raise ReplayError(f"Dataset endpoint unavailable ({type(exc).__name__})") from None

    dataset = json.loads(get("/api/datasets"))
    if dataset.get("id") != "office-v1":
        raise ReplayError("The server did not return office-v1.")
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
            raise ReplayError("Unexpected dev session name.")
        dst = root / name
        dst.mkdir()
        # No visual data enters the live replay; the loader expects an ARKit CSV, so provide only its header.
        allow = {"imu.csv", "mag_raw.csv", "meta.json"}
        if kind == "survey":
            allow |= {"arkit_pose.csv", "anchors.csv", "quality.json", "heading.csv", "ble.csv",
                      "signs.csv", "marks.csv", "device.csv", "depth_lateral.csv", "baro.csv", "pedometer.csv"}
        else:
            allow.add("ui.csv")  # Optional, observed UI diagnostics only; never used as a replay input.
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
            raise ReplayError(f"A {kind} archive is missing replay inputs.")
        (survey if kind == "survey" else live).append(dst)
    if not survey or not live:
        raise ReplayError("No eligible dev survey or live sessions.")
    # Extra live runs outside office-v1 (e.g. the latest field test): same camera-off inputs, reported separately.
    extra = []
    for name in extra_live:
        if not re.fullmatch(r"mag_[0-9]{8}_[0-9]{6}_files", name):
            raise ReplayError("Unexpected extra live session name.")
        dst = root / "extra" / name
        dst.mkdir(parents=True)
        with zipfile.ZipFile(io.BytesIO(get("/api/sessions/" + urllib.parse.quote(name + ".zip", safe="")))) as archive:
            for member in archive.infolist():
                leaf = Path(member.filename).name
                if not member.is_dir() and leaf in {"imu.csv", "mag_raw.csv", "meta.json", "ui.csv"}:
                    with (dst / leaf).open("xb") as out, archive.open(member) as src:
                        shutil.copyfileobj(src, out)
        (dst / "arkit_pose.csv").write_text("t_ms\n", encoding="utf-8")
        if not (dst / "imu.csv").is_file():
            raise ReplayError("An extra live archive is missing replay inputs.")
        extra.append(dst)
    return map_path, survey, live, extra


def published_ui_summary(sessions):
    """Summarize actual published positions, not track.csv candidates or visual review."""
    known_reasons = REPLAY_JUMP_REASONS | {"manual_fix", "visual_fix"}
    known_states = {"searching", "tracking", "lost", "coasting"}
    states, jumps = Counter(), Counter()
    files = ticks = shown = converged = 0
    for session in sessions:
        path = session / "ui.csv"
        if not path.is_file():
            continue
        before = ticks
        last_position = None
        with path.open(newline="", encoding="utf-8") as stream:
            for row in csv.DictReader(stream):
                ticks += 1
                shown += bool(row["x_cm"] and row["y_cm"])
                converged += row["converged"] == "1"
                state = row["loc_state"]
                states[state if state in known_states else "unknown"] += 1
                reason = row["jump_reason"]
                position = (float(row["x_cm"]), float(row["y_cm"])) if row["x_cm"] and row["y_cm"] else None
                # Every adoption is now labelled, even without a >3 m displayed jump.
                if reason and (reason != "challenger_relocation" or
                               (position and last_position and math.dist(position, last_position) > 300)):
                    jumps[reason if reason in known_reasons else "unknown"] += 1
                if position is not None:
                    last_position = position
        files += ticks > before
    if not ticks:
        return None  # Old or header-only logs are missing observations, not zero jumps.
    return {"sessions": files, "ticks": ticks, "shown_share": round(shown / ticks, 3),
            "converged_share": round(converged / ticks, 3), "states": dict(states),
            "jumps_gt_3m": sum(jumps.values()), "jump_reasons": dict(jumps)}


def stall_windows(rows):
    """One stall per plateau: >=100 cm PDR with <30 cm reported path.

    Do not bridge an unreported fix or a timestamp gap. Old, untimed exports
    cannot establish continuity and are unavailable, not zero.
    """
    if any(row[2] is None for row in rows):
        return None
    windows = []
    pdr_cm = shown_cm = 0.0
    start = 1
    for i, ((a, p, t, _), (b, q, u, _)) in enumerate(zip(rows, rows[1:]), start=1):
        contiguous = p is not None and q is not None and 0 < u - t <= 2500
        if contiguous:
            shown_cm += math.dist(p, q)
        if not contiguous or shown_cm >= 30:
            if pdr_cm >= 100:
                windows.append(range(start, i))
            pdr_cm = shown_cm = 0.0
            start = i + 1
            continue
        pdr_cm += math.dist(a, b)
    if pdr_cm >= 100:
        windows.append(range(start, len(rows)))
    return windows


def stall_count(rows):
    windows = stall_windows(rows)
    return None if windows is None else len(windows)


def stall_class(rows, window, motion, coast):
    # A plateau votes once, using the dominant contact by PDR distance.
    # No contact is not a vote for wall/furniture; missing telemetry is not a negative.
    contacts = Counter()
    measured = slide = lateral = below_gate = False
    states = set()
    for i in window:
        distance = math.dist(rows[i - 1][0], rows[i][0])
        if distance <= 0:
            continue
        if coast is not None:
            states.add(coast[i - 1])
        if not motion[i]:
            continue
        obstacle, approach, tried, shifted, missed = motion[i].split(":")
        measured = True
        if obstacle != "none":
            contacts[obstacle, approach] += distance
        slide |= tried == "1"
        lateral |= shifted == "1"
        below_gate |= missed == "1"
    obstacle, approach = min(contacts, key=lambda k: (-contacts[k], k)) if contacts else (
        ("none", "none") if measured else ("unavailable", "unavailable"))
    state = "mixed" if len(states) == 2 else "coast" if True in states else "tracking" if states else "unavailable"

    def flag(seen):
        return ("yes" if seen else "no") if measured else "unavailable"

    return obstacle, approach, flag(slide), flag(lateral), flag(below_gate), state


def aggregate(path, expected):
    tracks = {}
    coast_states = {}
    motion_states = {}
    heading_spread = []
    wall_hits = wall_trials = 0
    with path.open(newline="", encoding="utf-8") as stream:
        reader = csv.DictReader(stream)
        has_jump_reasons = "jump_reason" in (reader.fieldnames or ())
        has_coasting = "coasting" in (reader.fieldnames or ())
        has_wall_motion = "wall_motion" in (reader.fieldnames or ())
        for row in reader:
            if row["ref_x"] or row["ref_y"]:
                raise ReplayError("Unexpected reference data in no-reference replay.")
            if value := row.get("heading_spread_deg"):
                spread = float(value)
                if math.isfinite(spread) and spread >= 0:
                    heading_spread.append(spread)
            hits, trials = row.get("wall_hits"), row.get("wall_trials")
            if hits or trials:
                if not hits or not trials:
                    raise ReplayError("Invalid replay wall-hit counts.")
                hits, trials = int(hits), int(trials)
                if not 0 <= hits <= trials or trials == 0:
                    raise ReplayError("Invalid replay wall-hit counts.")
                wall_hits += hits
                wall_trials += trials
            key = (row["session"], int(row["run"]))
            pdr = (float(row["odo_x"]), float(row["odo_y"]))
            shown = (float(row["est_x"]), float(row["est_y"])) if row["converged"] == "1" else None
            t = row.get("t_ms")
            reason = row.get("jump_reason")
            if reason not in REPLAY_JUMP_REASONS:
                reason = "unattributed" if has_jump_reasons else "unavailable"
            tracks.setdefault(key, []).append((pdr, shown, int(t) if t else None, reason))
            if has_wall_motion:
                sample = row["wall_motion"]
                if sample and not re.fullmatch(r"(?:wall|furniture|unknown|none):"
                                               r"(?:head_on|grazing|unknown|none):[01]:[01]:[01]", sample):
                    raise ReplayError("Invalid replay wall-motion classification.")
                motion_states.setdefault(key, []).append(sample)
            if has_coasting:
                state = row["coasting"]
                if state not in {"0", "1"}:
                    raise ReplayError("Invalid replay coast state.")
                coast_states.setdefault(key, []).append(state == "1")
    if tracks.keys() != expected:
        raise ReplayError(f"Incomplete replay: got {len(tracks)} tracks, expected {len(expected)}.")
    jumps = Counter()
    gap_jumps = reported = ticks = tracks_with_fix = 0
    fused_cm, paired_pdr_cm, all_pdr_cm = 0., 0., 0.
    first_fix_s, first_fix_m = [], []
    stalls = 0
    classes = Counter()
    coast_ms = total_ms = 0
    longest_coast_cm = 0.0
    coast_available = has_coasting
    for key, rows in tracks.items():
        windows = stall_windows(rows)
        stalls = None if stalls is None or windows is None else stalls + len(windows)
        if windows is not None and has_wall_motion:
            for window in windows:
                classes[stall_class(rows, window, motion_states[key], coast_states.get(key))] += 1
        odometry = [row[0] for row in rows]
        if has_coasting:
            # A replay row's state holds until the next row of the same run.
            # No interval is extrapolated after the last tick.
            continuous_cm = 0.0
            for coasting, a, b in zip(coast_states[key], rows, rows[1:]):
                if a[2] is None or b[2] is None or b[2] < a[2]:
                    coast_available = False
                    break
                elapsed_ms = b[2] - a[2]
                total_ms += elapsed_ms
                if coasting:
                    coast_ms += elapsed_ms
                    continuous_cm += math.dist(a[0], b[0])
                    longest_coast_cm = max(longest_coast_cm, continuous_cm)
                else:
                    continuous_cm = 0.0
        points = [(i, p) for i, (_, p, _, _) in enumerate(rows) if p is not None]
        ticks += len(rows)
        reported += len(points)
        tracks_with_fix += bool(points)
        all_pdr_cm += sum(math.dist(a, b) for a, b in zip(odometry, odometry[1:]))
        if points:
            i = points[0][0]
            first_fix_m.append(sum(math.dist(a, b) for a, b in zip(odometry[:i], odometry[1:i + 1])) / 100)
            if rows[0][2] is not None and rows[i][2] is not None:
                first_fix_s.append((rows[i][2] - rows[0][2]) / 1000)
        # Reappearing counts as a jump from the last reported point. Attribute to the
        # landing tick; a reporting gap alone does not establish loss/recovery.
        for (i, a), (j, b) in zip(points, points[1:]):
            distance = math.dist(a, b)
            if distance > 300:
                jumps[rows[j][3]] += 1
                gap_jumps += j > i + 1
            fused_cm += distance
            paired_pdr_cm += sum(math.dist(odometry[k], odometry[k + 1]) for k in range(i, j))
    heading_spread.sort()
    return {"jumps_gt_3m": sum(jumps.values()), "jump_reasons": dict(jumps),
            "jump_reasons_available": has_jump_reasons, "jumps_after_reporting_gap": gap_jumps,
            "median_heading_spread_deg": statistics.median(heading_spread) if heading_spread else None,
            "p90_heading_spread_deg": heading_spread[round(0.9 * (len(heading_spread) - 1))] if heading_spread else None,
            "heading_spread_samples": len(heading_spread),
            "wall_hits": wall_hits if wall_trials else None, "wall_trials": wall_trials if wall_trials else None,
            "stall_count": stalls,
            "stall_classes": [
                {"obstacle": o, "approach": a, "slide_attempted": s, "lateral_attempted": l,
                 "below_global_retry_gate": g, "coast": c, "count": n}
                for (o, a, s, l, g, c), n in sorted(classes.items())
            ] if has_wall_motion and stalls is not None else None,
            "coast_time_share": round(coast_ms / total_ms, 4) if coast_available and total_ms else None,
            "longest_coast_m": round(longest_coast_cm / 100, 2) if coast_available else None,
            "fused_m": round(fused_cm / 100, 2),
            "pdr_matched_m": round(paired_pdr_cm / 100, 2), "pdr_all_m": round(all_pdr_cm / 100, 2),
            "fused_pdr_ratio": round(fused_cm / paired_pdr_cm, 3) if paired_pdr_cm else None,
            "report_share": round(reported / ticks, 3), "tracks_with_fix": tracks_with_fix,
            "median_first_fix_s": round(statistics.median(first_fix_s), 2) if first_fix_s else None,
            "median_first_fix_m": round(statistics.median(first_fix_m), 2) if first_fix_m else None}


def source_tree(commit, repo, dst, env):
    # Only tracked package files; no branch changes, raw data or build state copied from the repo.
    archive_bytes = subprocess.check_output(
        ["git", "archive", "--format=zip", commit, "ios/HPASSKit"],
        cwd=repo, env=env, stderr=subprocess.DEVNULL)
    with zipfile.ZipFile(io.BytesIO(archive_bytes)) as archive:
        archive.extractall(dst)
    return dst / "ios/HPASSKit"


def evaluator_arguments(map_path, survey, tests, runs, track):
    """Keep the serial and parallel blind replay inputs and flags identical."""
    return ("--map", str(map_path), "--build", ",".join(map(str, survey)),
            "--test", ",".join(map(str, tests)), "--map-build", "production", "--motion", "pdr-imu",
            "--no-reference", "--no-ble", "--rooms", "--carry-motion", "--runs", str(runs),
            "--odo-out", str(track))


def build_replay_evaluator(swift, package, scratch, log_path, env):
    """Build a revision once, without sharing compiler state with the other arm."""
    with log_path.open("xb") as log:
        process = subprocess.run([swift, "build", "-c", "release", "--package-path", str(package),
                                  "--scratch-path", str(scratch), "--product", "hpass-eval"],
                                 env=env, stdout=log, stderr=subprocess.STDOUT)
    if process.returncode:
        raise ReplayError("Could not build the exact replay evaluator.")
    executable = scratch / "release" / "hpass-eval"
    # SwiftPM can use a release-directory symlink for the target triple; the
    # resolved binary must still belong to this revision's own scratch build.
    if (not executable.is_file() or not os.access(executable, os.X_OK)
            or not executable.resolve().is_relative_to(scratch.resolve())):
        raise ReplayError("The replay evaluator was not built in its isolated scratch directory.")
    return executable.resolve()


def markdown(result):
    lines = ["", HEADING, "",
             f'{result["dev_survey"]} dev surveys; {result["dev_live"]} dev live sessions.']
    if "runs_per_session" not in result:
        return "\n".join(lines)
    lines.append(f'{result["runs_per_session"]} runs per session and revision; no reference track.')
    groups = [("", "")]
    if result.get("extra_live"):
        groups.append(("extra_", f'Extra live sessions outside office-v1 ({result["extra_live"]}), same map:'))
    for prefix, title in groups:
        lines.extend([""] + ([title, ""] if title else []) + [
            "| Revision | Jumps > 3 m | Estimated path / matched PDR path | Reporting share | Median first fix (s / m) |",
            "|---|---:|---:|---:|---:|"])
        for name in ("baseline", "candidate"):
            m = result[prefix + name]
            revision = "worktree @ " if name == "candidate" and result.get("candidate_worktree") else ""
            ratio = m["fused_pdr_ratio"]
            path_ratio = "n/a" if ratio is None else f"{ratio:.3f}×"
            ttff = " / ".join("n/a" if m[k] is None else f"{m[k]:.2f}"
                              for k in ("median_first_fix_s", "median_first_fix_m"))
            lines.append(f'| {name.title()} ({revision}`{result[name + "_commit"][:12]}`) | {m["jumps_gt_3m"]} | '
                         f'{path_ratio} | {m["report_share"]:.1%} | {ttff} |')
        lines.extend(["", "| Revision | Replay jump reasons (> 3 m) | Of those, after a reporting gap |",
                      "|---|---|---:|"])
        for name in ("baseline", "candidate"):
            m = result[prefix + name]
            if m["jump_reasons_available"]:
                reasons = ", ".join(f"`{reason}`: {count}" for reason, count in sorted(m["jump_reasons"].items()))
            else:
                reasons = f'unavailable (older evaluator): {m["jumps_gt_3m"]}'
            lines.append(f'| {name.title()} | {reasons or "none"} | {m["jumps_after_reporting_gap"]} |')
        lines.extend(["", "| Revision | Particle heading spread p50 / p90 (°) | Wall / boundary hits per particle proposal |",
                      "|---|---:|---:|"])
        for name in ("baseline", "candidate"):
            m = result[prefix + name]
            spread = m["median_heading_spread_deg"]
            heading = "unavailable" if spread is None else (
                f'{spread:.1f} / {m["p90_heading_spread_deg"]:.1f} (n={m["heading_spread_samples"]})')
            hits, trials = m["wall_hits"], m["wall_trials"]
            wall = "unavailable" if trials is None else f"{hits:,} / {trials:,} ({hits / trials:.1%})"
            lines.append(f"| {name.title()} | {heading} | {wall} |")
        lines.extend(["", "| Revision | Replay stalls (≥1 m PDR, <0.3 m estimate path) |",
                      "|---|---:|"])
        for name in ("baseline", "candidate"):
            count = result[prefix + name].get("stall_count")
            lines.append(f'| {name.title()} | {"unavailable" if count is None else count} |')
        lines.extend(["", "| Revision | Obstacle | Approach | Tangent tried | Lateral tried | Below 90% global gate | Phase | Stalls |",
                      "|---|---|---|---|---|---|---|---:|"])
        for name in ("baseline", "candidate"):
            groups_of_stalls = result[prefix + name].get("stall_classes")
            if not groups_of_stalls:
                count = "unavailable" if groups_of_stalls is None else "0"
                lines.append(f"| {name.title()} | — | — | — | — | — | — | {count} |")
            else:
                for group in groups_of_stalls:
                    fields = ["obstacle", "approach", "slide_attempted", "lateral_attempted",
                              "below_global_retry_gate", "coast", "count"]
                    lines.append("| " + " | ".join([name.title()] + [str(group[k]) for k in fields]) + " |")
        lines.extend(["", "| Revision | Replay time coasting | Longest coast (PDR m) |", "|---|---:|---:|"])
        for name in ("baseline", "candidate"):
            m = result[prefix + name]
            share, distance = m.get("coast_time_share"), m.get("longest_coast_m")
            share_text = "unavailable" if share is None else f"{share:.1%}"
            distance_text = "unavailable" if distance is None else f"{distance:.2f}"
            lines.append(f"| {name.title()} | {share_text} | {distance_text} |")
    for label, key in (("Office-v1", "recorded_ui"), ("Extra live", "extra_recorded_ui")):
        if (m := result.get(key)) is not None:
            lines.append(f'\n{label} recorded UI (not replay): {m["sessions"]} logs, '
                         f'{m["shown_share"]:.1%} visible, {m["converged_share"]:.1%} converged, '
                         f'{m["jumps_gt_3m"]} jumps > 3 m.')
    return "\n".join(lines)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", default="origin/main", help="Pin the pre-change commit for comparisons.")
    candidate = parser.add_mutually_exclusive_group()
    candidate.add_argument("--candidate", default="HEAD")
    candidate.add_argument("--candidate-worktree", action="store_true",
                           help="Build the uncommitted HPASSKit checkout without creating a commit.")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--jobs", type=int, default=1,
                        help="Opt in to bounded parallel replay after separate exact-revision builds (default: 1).")
    parser.add_argument("--format", choices=("json", "markdown"), default="json",
                        help="Markdown reports missing credentials or HTTP 401/403 as a successful skip.")
    parser.add_argument("--extra-live", default="",
                        help="File listing extra live session names (one per line, # comments) replayed and reported separately.")
    parser.add_argument("--prepare-only", action="store_true", help="Check access to every dev input without compiling Swift.")
    args = parser.parse_args(argv)
    if args.runs <= 0:
        parser.error("--runs must be positive.")
    if args.jobs <= 0:
        parser.error("--jobs must be positive.")
    swift = shutil.which("swift")
    if not swift and not args.prepare_only:
        parser.exit(2, "Swift not found; use a Swift-equipped macOS/Linux host.\n")
    # A user may have TMPDIR inside the checkout; explicitly reject that for private data.
    repo = Path(__file__).resolve().parents[2]
    if Path(tempfile.gettempdir()).resolve().is_relative_to(repo):
        parser.exit(2, "The system temp directory must be outside the repository.\n")
    with tempfile.TemporaryDirectory(prefix="hpass-office-wall-") as tmp:
        root = Path(tmp)
        try:
            extra_names = []
            if args.extra_live:
                for line in Path(args.extra_live).read_text(encoding="utf-8").splitlines():
                    line = line.split("#", 1)[0].strip()
                    if line:
                        extra_names.append(line)
            map_path, survey, live, extra = download_dev(root, extra_names)
        except DatasetAccessDenied:
            if args.format != "markdown":
                raise
            print(f"\n{HEADING}\n\nskipped: no access")
            return
        result = {"dataset": "office-v1", "dev_survey": len(survey), "dev_live": len(live), "extra_live": len(extra)}
        if not args.prepare_only:
            result["recorded_ui"] = published_ui_summary(live)
            if extra:
                result["extra_recorded_ui"] = published_ui_summary(extra)
            env = {k: v for k, v in os.environ.items() if k not in PRIVATE_ENV}
            env["SWIFT_DETERMINISTIC_HASHING"] = "1"
            result["runs_per_session"] = args.runs
            if args.candidate_worktree:
                result["candidate_worktree"] = True
            parallel_tasks = []
            for name, ref in (("baseline", args.baseline), ("candidate", args.candidate)):
                # Archive exact revisions unless explicitly re-evaluating uncommitted code.
                use_worktree = name == "candidate" and args.candidate_worktree
                try:
                    commit = subprocess.check_output(
                        ["git", "rev-parse", "--verify", "--end-of-options", ref + "^{commit}"],
                        cwd=repo, env=env, stderr=subprocess.DEVNULL, text=True).strip()
                    package = repo / "ios/HPASSKit" if use_worktree else source_tree(commit, repo, root / name, env)
                except subprocess.CalledProcessError:
                    raise ReplayError(f"Could not archive the {name} HPASSKit revision.") from None
                result[name + "_commit"] = commit
                executable = None
                if args.jobs > 1 and (live or extra):
                    executable = build_replay_evaluator(
                        swift, package, root / f"{name}-swift-build", root / f"{name}-build.log", env)
                for prefix, tests in (("", live), ("extra_", extra)):
                    if not tests:
                        continue
                    key = prefix + name
                    expected = {(p.name, run) for p in tests for run in range(1, args.runs + 1)}
                    if executable is not None:
                        # Reserve the original report order regardless of completion order.
                        result[key] = None
                        output = "track.csv"
                        argv = evaluator_arguments(map_path, survey, tests, args.runs, output)
                        parallel_tasks.append((key, expected, ReplayCommand((str(executable), *argv), (output,))))
                        continue
                    track = root / (key + ".csv")
                    scratch = ["--scratch-path", str(root / "worktree-build")] if use_worktree else []
                    with (root / (key + ".log")).open("w", encoding="utf-8") as log:
                        process = subprocess.run([swift, "run", "-c", "release", "--package-path", str(package), *scratch,
                                                  "hpass-eval", *evaluator_arguments(map_path, survey, tests, args.runs, track)],
                                                 env=env, stdout=log, stderr=subprocess.STDOUT)
                        if process.returncode:
                            raise ReplayError(f"{name} hpass-eval failed (exit {process.returncode}).")
                    result[key] = aggregate(track, expected)
            if parallel_tasks:
                try:
                    completed = dispatch_replay_commands(root / "parallel-replay",
                                                        [command for _, _, command in parallel_tasks],
                                                        env=env, jobs=args.jobs, timeout_s=40 * 60)
                except ReplayDispatchError as error:
                    raise ReplayError(str(error)) from None
                for (key, expected, _), outcome in zip(parallel_tasks, completed, strict=True):
                    result[key] = aggregate(outcome.outputs[0], expected)
        print(markdown(result) if args.format == "markdown" else json.dumps(result, indent=2))


if __name__ == "__main__":
    try:
        main()
    except ReplayError as error:
        raise SystemExit(str(error)) from None
    except Exception as error:  # Deliberately suppress raw request, archive and session diagnostics.
        raise SystemExit(f"Office replay failed ({type(error).__name__}).") from None
