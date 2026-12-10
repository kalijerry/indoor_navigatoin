"""Build office-v1 on macOS from Lab-prepared dev ZIPs; never certify an existing package."""
import argparse
from datetime import datetime, timezone
import hashlib
import io
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

if __package__:
    from .legacy_layers import magnetic_view, map_root, require, sha
else:
    from legacy_layers import magnetic_view, map_root, require, sha

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools/lab"))
from office_dataset import approved_surveys

CATALOG = ROOT / "docs/datasets/office-v1.json"
DATA = ROOT.parent / "hpass-data"
DIGEST = re.compile("[0-9a-f]{64}")


def approved():
    return approved_surveys(json.loads(CATALOG.read_bytes()))


def verify_receipt(r, *, geometry_sha, package_sha):
    mid, names = approved()
    require((r["schema"], r["dataset"], r["map_id"], r["source"]) ==
            ("office-build-receipt/1", "office-v1", mid, "local-dev-survey-build") and
            sorted(r["sessions"]) == names and sorted(r["inputs_sha256"]) == names,
            "not the approved office build inputs")
    require(r["map_sha256"] == geometry_sha and r["package_sha256"] == package_sha and
            all(DIGEST.fullmatch(v) for v in [package_sha, geometry_sha, r["report_sha256"],
                r["builder"]["binary_sha256"], *r["inputs_sha256"].values()]) and
            re.fullmatch("[0-9a-f]{40}", r["builder"]["commit"]) and r["builder"]["tool"] == "hpass-build",
            "invalid build identity/digest")
    require(datetime.fromisoformat(r["built_at"].replace("Z", "+00:00")).utcoffset() is not None and
            r["parameters"] == parameters(mid, names), "missing time zone or unexpected build parameters")


def parameters(mid, names):
    # Paths are relative to a clean private staging directory; exactly these argv reach hpass-build.
    return ["--map", "map.json", "--sessions", ",".join(names), "--id", mid, "--kind", "room",
            "--name", "office", "--out", "bundle.hpmp", "--report", "report.json"]


def file_sha(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def stage_zip(archive, work, name, mid):
    """Exactly one expected top-level session. Never extract archive-supplied paths."""
    dest = work / name
    dest.mkdir()
    digest = sha(archive)
    with zipfile.ZipFile(io.BytesIO(archive)) as z:
        for obj in z.infolist():
            parts = obj.filename.rstrip("/").split("/")
            require(parts[0] == name and len(parts) <= 2, "unexpected session ZIP member")
            if obj.is_dir():
                continue
            require(len(parts) == 2 and re.fullmatch(r"[A-Za-z0-9_-]+\.[A-Za-z0-9]+", parts[1]),
                    "expected flat session files")
            with z.open(obj) as src, (dest / parts[1]).open("xb") as out:
                shutil.copyfileobj(src, out)
    meta = json.loads((dest / "meta.json").read_bytes())
    quality = json.loads((dest / "quality.json").read_bytes())
    require(meta.get("survey") is True and meta["map_id"] == mid and not meta.get("live") and
            meta.get("purpose") in (None, "build") and meta.get("role") != "gt_companion" and
            quality.get("kept") is True and all((dest / leaf).is_file() for leaf in
                ("anchors.csv", "arkit_pose.csv", "imu.csv", "mag_raw.csv")), "unqualified survey")
    return digest


def check_output(work, receipt_pin, field_cells):
    # Use the same pinned-file and magnetic-layer readers as a site manifest. We have no site calibration here.
    if __package__:
        from .spatial_manifest import pinned
    else:
        from spatial_manifest import pinned
    receipt = json.loads(pinned(work, dict(uri="receipt.json", sha256=receipt_pin), 16 << 10))
    geometry = dict(uri="map.json", sha256=receipt["map_sha256"])
    geom = pinned(work, geometry)
    blob = pinned(work, dict(uri="bundle.hpmp", sha256=receipt["package_sha256"]))
    verify_receipt(receipt, geometry_sha=sha(geom), package_sha=sha(blob))
    view = magnetic_view(blob, geom, receipt["map_id"], "office", geometry)
    require(len(view["cells"]) == field_cells > 0, "package/report field count mismatch")


def build_binary(work):
    # Bind the built product to the actual source checkout, including untracked inputs.
    pkg = ROOT / "ios/HPASSKit"
    require(not subprocess.check_output(["git", "status", "--porcelain", "--untracked-files=all",
                                         "--", "ios/HPASSKit"], cwd=ROOT), "dirty Swift package")
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    args = ["swift", "build", "--package-path", str(pkg), "--scratch-path", str(work / "build"), "-c", "release"]
    subprocess.run([*args, "--product", "hpass-build"], check=True)
    binary = Path(subprocess.check_output([*args, "--show-bin-path"], text=True).strip()) / "hpass-build"
    return binary, commit


def build(zip_dir, map_path, *, prepared_root=None):
    mid, names = approved()
    data = (DATA if prepared_root is None else prepared_root).resolve(strict=True)
    require(not data.is_relative_to(ROOT), "private data root must be outside the repository")
    zip_dir, map_path = Path(zip_dir).resolve(strict=True), Path(map_path).resolve(strict=True)
    require(zip_dir.is_relative_to(data) and map_path.is_relative_to(data) and
            map_path.name == f"map_{mid}.json", "inputs must be the private office survey ZIPs and standalone map")
    files = {n: zip_dir / (n + ".zip") for n in names}
    if prepared_root is not None:
        require(set(data.iterdir()) == {*files.values(), map_path}, "unexpected prepared inputs")
    missing = sum(not p.is_file() or p.resolve().parent != zip_dir or p.is_symlink() for p in files.values())
    errors = []
    if missing:
        errors.append(f"{missing}/{len(names)} approved dev ZIPs missing or redirected")
    if sys.platform != "darwin" or shutil.which("swift") is None:
        errors.append("hpass-build HPMP encoding requires macOS (Darwin Foundation) and Swift")
    require(not errors, "; ".join(errors))
    twin = data if prepared_root is not None else data / "twin"
    require(twin.resolve() == twin and not twin.is_symlink(), "redirected output directory")
    twin.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=twin) as temp:
        work = Path(temp)
        geom = map_path.read_bytes()
        map_root(geom)
        (work / "map.json").write_bytes(geom)
        hashes = {n: stage_zip(p.read_bytes(), work, n, mid) for n, p in files.items()}
        binary, commit = build_binary(work)
        params = parameters(mid, names)
        subprocess.run([binary, *params], cwd=work, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        blob = (work / "bundle.hpmp").read_bytes()
        report = json.loads((work / "report.json").read_bytes())
        require(report["mapId"] == mid and report["fieldCells"] > 0 and
                report["packageBytes"] == len(blob) and not report.get("live") and not report["tests"] and
                sorted(q["name"] for q in report["quality"]) == names, "incomplete or unexpected build report")
        now = datetime.now(timezone.utc)
        r = dict(schema="office-build-receipt/1", dataset="office-v1", map_id=mid, source="local-dev-survey-build",
                 built_at=now.isoformat(), sessions=names, inputs_sha256=hashes, map_sha256=sha(geom),
                 package_sha256=sha(blob), report_sha256=file_sha(work / "report.json"), parameters=params,
                 runner=dict(os=platform.system(), os_version=platform.mac_ver()[0], arch=platform.machine(),
                             run_id=os.environ.get("GITHUB_RUN_ID"), run_attempt=os.environ.get("GITHUB_RUN_ATTEMPT")),
                 builder=dict(tool="hpass-build", commit=commit, binary_sha256=file_sha(binary)))
        receipt = (json.dumps(r, indent=2) + "\n").encode("utf-8")
        (work / "receipt.json").write_bytes(receipt)
        check_output(work, sha(receipt), report["fieldCells"])
        out = work / "verified"
        out.mkdir()
        members = ["bundle.hpmp", "receipt.json"]
        if prepared_root is None:
            members.extend(["report.json", "map.json"])
        for member in members:
            (work / member).rename(out / member)
        final = twin / ("artifact" if prepared_root is not None else now.strftime("office-dev-%Y%m%dT%H%M%S%fZ"))
        require(not final.exists(), "output already exists")
        out.rename(final)
        return final / "receipt.json"


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    src = cli.add_mutually_exclusive_group(required=True)
    src.add_argument("--prepared", type=Path, help="fresh external work dir from prepare-private --office-package")
    src.add_argument("--zip-dir", help="offline handoff under sibling hpass-data")
    cli.add_argument("--map", help="standalone geometry for --zip-dir")
    args = cli.parse_args()
    try:
        if args.prepared and not args.map:
            mid, _ = approved()
            p = build(args.prepared, args.prepared / f"map_{mid}.json", prepared_root=args.prepared)
        elif args.zip_dir and args.map:
            p = build(args.zip_dir, args.map)
        else:
            cli.error("use --prepared DIR or --zip-dir DIR --map FILE")
    except Exception:
        cli.exit(1, "Office input, build or package verification failed; no artifact issued.\n")
    print(p, "sha256=" + file_sha(p))
