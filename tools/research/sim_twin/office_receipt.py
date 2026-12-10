"""Offline Mac handoff: build from the frozen dev ZIP allowlist, never certify an existing package."""
import argparse
from datetime import datetime, timezone
import hashlib
import io
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

if __package__:
    from .legacy_layers import map_root, require, sha
    from .simulate import decode_hpmp
else:
    from legacy_layers import map_root, require, sha
    from simulate import decode_hpmp

ROOT = Path(__file__).resolve().parents[3]
CATALOG = ROOT / "docs/datasets/office-v1.json"
DATA = ROOT.parent / "hpass-data"
DIGEST = re.compile("[0-9a-f]{64}")


def approved():
    doc = json.loads(CATALOG.read_bytes())
    require((doc["id"], doc["status"]) == ("office-v1", "approved"), "dataset not approved")
    mid = doc["map"]["map_id"]
    rows = [s for s in doc["sets"]["dev"] if s["map_id"] == mid and s["kind"] == "survey" and
            s["reference"] == "survey_anchor_registered"]
    names = sorted(r["name"] for r in rows)
    require(len(names) == len(set(names)) == 7 and
            all(re.fullmatch(r"ios_survey_20261112_[0-9]{6}", n) for n in names) and
            all(r["file"] == r["name"] + ".zip" for r in rows), "unexpected frozen dev survey list")
    return mid, names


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
            meta.get("purpose") != "test" and quality.get("kept") is True, "unqualified survey")
    return digest


def build(zip_dir, map_path):
    mid, names = approved()
    data = DATA.resolve(strict=True)
    require(not data.is_relative_to(ROOT), "private data root must be outside the repository")
    zip_dir, map_path = Path(zip_dir).resolve(strict=True), Path(map_path).resolve(strict=True)
    require(zip_dir.is_relative_to(data) and map_path.is_relative_to(data) and
            map_path.name == f"map_{mid}.json", "inputs must be the private office survey ZIPs and standalone map")
    files = {n: zip_dir / (n + ".zip") for n in names}
    missing = sum(not p.is_file() or p.resolve().parent != zip_dir or p.is_symlink() for p in files.values())
    errors = []
    if missing:
        errors.append(f"{missing}/{len(names)} approved dev ZIPs missing or redirected")
    if sys.platform != "darwin" or shutil.which("swift") is None:
        errors.append("hpass-build HPMP encoding requires macOS (Darwin Foundation) and Swift")
    require(not errors, "; ".join(errors))
    pkg = ROOT / "ios/HPASSKit"
    # Bind the built product to the actual source checkout, including untracked inputs.
    require(not subprocess.check_output(["git", "status", "--porcelain", "--untracked-files=all",
                                         "--", "ios/HPASSKit"], cwd=ROOT), "dirty Swift package")
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    twin = data / "twin"
    require(twin.resolve().parent == data and not twin.is_symlink(), "redirected output directory")
    twin.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=twin) as temp:
        work = Path(temp)
        geom = map_path.read_bytes()
        standalone = map_root(geom)
        (work / "map.json").write_bytes(geom)
        hashes = {n: stage_zip(p.read_bytes(), work, n, mid) for n, p in files.items()}
        args = ["swift", "build", "--package-path", str(pkg), "--scratch-path", str(work / "build"), "-c", "release"]
        subprocess.run([*args, "--product", "hpass-build"], check=True)
        binary = Path(subprocess.check_output([*args, "--show-bin-path"], text=True).strip()) / "hpass-build"
        params = parameters(mid, names)
        subprocess.run([binary, *params], cwd=work, check=True, stdout=subprocess.DEVNULL)
        blob = (work / "bundle.hpmp").read_bytes()
        decoded = decode_hpmp(blob, mid)
        del decoded["magField"]
        report = json.loads((work / "report.json").read_bytes())
        require(decoded == standalone and report["mapId"] == mid and report["fieldCells"] > 0 and
                report["packageBytes"] == len(blob) and not report.get("live") and not report["tests"] and
                {q["name"] for q in report["quality"]} == set(names), "incomplete or unexpected build report")
        now = datetime.now(timezone.utc)
        r = dict(schema="office-build-receipt/1", dataset="office-v1", map_id=mid, source="local-dev-survey-build",
                 built_at=now.isoformat(), sessions=names, inputs_sha256=hashes, map_sha256=sha(geom),
                 package_sha256=sha(blob), report_sha256=file_sha(work / "report.json"), parameters=params,
                 builder=dict(tool="hpass-build", commit=commit, binary_sha256=file_sha(binary)))
        verify_receipt(r, geometry_sha=sha(geom), package_sha=sha(blob))
        out = work / "verified"
        out.mkdir()
        for member in ("bundle.hpmp", "report.json", "map.json"):
            (work / member).rename(out / member)
        (out / "receipt.json").write_text(json.dumps(r, indent=2) + "\n", encoding="utf-8")
        final = twin / now.strftime("office-dev-%Y%m%dT%H%M%S%fZ")
        out.rename(final)
        return final / "receipt.json"


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--zip-dir", required=True)
    cli.add_argument("--map", required=True)
    args = cli.parse_args()
    try:
        p = build(args.zip_dir, args.map)
    except (ValueError, OSError, subprocess.CalledProcessError) as exc:
        cli.exit(1, f"{exc}\n")
    print(p, "sha256=" + file_sha(p))
