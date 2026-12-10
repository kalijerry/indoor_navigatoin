#!/usr/bin/env python3
"""Offline, seeded, camera-free HPASS replay fixture. No network or data discovery."""
import argparse
import csv
import hashlib
import json
import math
from pathlib import Path
import random
import re
import struct
import sys
import tempfile
import zlib
from collections import defaultdict
from contextlib import ExitStack

ROOT = Path(__file__).resolve().parents[3]
DATA = ROOT.parent / "hpass-data"
sys.path.insert(0, str(ROOT / "tools/lab"))
from office_metrics import Unit

STEP = 50  # navigation grid spacing (cm), independent of the magnetic cells
HZ = 50
IMU = "t_ms,ax,ay,az,gx,gy,gz,mx,my,mz,mag_acc,qw,qx,qy,qz,heading_deg,gvx,gvy,gvz"
MAX_BYTES = 64 << 20


def check(ok, message):
    if not ok:
        raise ValueError(message)


def decode_hpmp(blob, expected_map_id=None):
    """MapPackage.swift v1: raw DEFLATE, then length-prefixed LE sections."""
    dec = zlib.decompressobj(-15)
    raw = dec.decompress(blob, MAX_BYTES + 1)
    check(len(raw) <= MAX_BYTES and dec.eof and not dec.unused_data, "invalid HPMP compression")
    check(raw[:6] == b"HPMP\x01\x00", "not HPMP v1")
    off, sections = 6, []
    while off < len(raw):
        check(len(sections) < 8 and off + 4 <= len(raw), "invalid HPMP section count")
        size, = struct.unpack_from("<I", raw, off)
        off += 4
        check(off + size <= len(raw), "truncated HPMP section")
        sections.append(memoryview(raw)[off:off + size])
        off += size
    check(len(sections) >= 5, "incomplete HPMP")
    meta, geom = [json.loads(s.tobytes()) for s in sections[:2]]
    if expected_map_id is not None:
        # hpass-build writes origin="cloud" even when run locally. Only the
        # independently pinned, allowlisted receipt identifies the build inputs.
        check(meta.get("id") == expected_map_id, "wrong map")
    if "data" in geom:
        geom = geom["data"]
        if isinstance(geom, str):
            geom = json.loads(geom)
    field = sections[2]
    check(len(field) >= 16, "missing magnetic field")
    w, h, cell, n = struct.unpack_from("<fffI", field)
    check(all(math.isfinite(x) and x > 0 for x in (w, h, cell)), "invalid field dimensions")
    check(math.isclose(w, float(geom["width"]), abs_tol=.02) and
          math.isclose(h, float(geom["height"]), abs_tol=.02), "geometry/field mismatch")
    count = math.ceil(w / cell) * math.ceil(h / cell)
    check(0 < n <= count <= 1_000_000 and len(field) == 16 * (1 + n), "invalid field grid")
    cells, sigma = [None] * count, [None] * count
    for i, *v in struct.iter_unpack("<I6h", field[16:]):
        check(i < count and cells[i] is None and min(v[0], v[2], *v[3:]) >= 0, "invalid field cell")
        cells[i], sigma[i] = [x / 100 for x in v[:3]], [x / 100 for x in v[3:]]
    geom["magField"] = dict(cellCm=cell, cells=cells, sigma=sigma)
    return geom


def load_office(bundle, receipt_sha256):
    # The external pin is supplied by the trusted local builder/owner, never learned
    # from an unknown package. Only read fixed, local filenames under hpass-data.
    check(bundle and re.fullmatch("[a-fA-F0-9]{64}", receipt_sha256 or ""), "office requires pinned build receipt")
    directory = Path(bundle).resolve(strict=True)
    check(DATA.resolve(strict=True) in directory.parents, "bundle must be inside sibling hpass-data")

    def read_pinned(name, digest, cap):
        p = (directory / name).resolve(strict=True)
        check(p.parent == directory and p.is_file() and p.stat().st_size <= cap, "invalid local input")
        payload = p.read_bytes()
        check(hashlib.sha256(payload).hexdigest() == digest.lower(), "digest mismatch")
        return payload

    receipt = json.loads(read_pinned("receipt.json", receipt_sha256, 16 << 10))
    manifest = json.loads((ROOT / "docs/datasets/office-v1.json").read_bytes())
    map_id = manifest["map"]["map_id"]
    approved = {s["name"] for s in manifest["sets"]["dev"] if s["kind"] == "survey" and
                s["map_id"] == map_id and s["reference"] == "survey_anchor_registered" and
                re.fullmatch(r"ios_survey_20261112_\d{6}", s["name"])}
    names = receipt["sessions"]
    check(receipt["dataset"] == manifest["id"] == "office-v1" and manifest["status"] == "approved" and
          receipt["map_id"] == map_id and receipt["source"] == "local-dev-survey-build" and
          isinstance(names, list) and names and len(names) == len(set(names)) and set(names) <= approved and
          re.fullmatch("[a-fA-F0-9]{64}", receipt["package_sha256"]), "unapproved dataset or provenance")
    return decode_hpmp(read_pinned("bundle.hpmp", receipt["package_sha256"], MAX_BYTES), map_id)


def toy_map():
    w, h, cell = 1200, 800, 50
    cells = []
    for y in range(0, h, cell):
        for x in range(0, w, cell):
            v = -39 + 6 * math.sin(x / 180 + y / 300)
            horizontal = 19 + 3 * math.cos(x / 210 - y / 130)
            cells.append([math.hypot(v, horizontal), v, horizontal])
    floor = [0, 0, w, 0, w, h, 0, h]
    return dict(width=w, height=h, floorPolygons=[floor], units=[dict(id="toy", category="room", polygon=floor)],
                obstaclePolygons=[[500, 200, 700, 200, 700, 600, 500, 600]], mapElementList=[],
                magField=dict(cellCm=cell, cells=cells))


def polygon(flat):
    check(len(flat) >= 6 and len(flat) % 2 == 0 and all(map(math.isfinite, flat)), "invalid polygon")
    return Unit("", list(zip(flat[::2], flat[1::2])))


def rectangle(e, center):
    x, y, w, h = (float(e[k]) for k in ("x", "y", "width", "height"))
    theta = math.radians(float(e.get("rotation", 0)))
    c, s = math.cos(theta), math.sin(theta)
    check(w > 0 and h > 0 and all(map(math.isfinite, (x, y, w, h, theta))), "invalid obstacle rectangle")
    points = []
    for dx, dy in [(0, 0), (w, 0), (w, h), (0, h)]:
        if center:
            dx, dy = dx - w / 2, dy - h / 2
        points.append((x + c * dx - s * dy, y + s * dx + c * dy))
    return Unit("", points)


def graph(geom):
    """A full segment plus 5 cm clearance lies inside its enclosing test disk.

    Deliberately conservative: no bridging seams or cutting new door holes.
    A center-point or endpoint test would allow crossing thin walls.
    """
    floors = list(map(polygon, geom["floorPolygons"]))
    blocks = list(map(polygon, geom.get("obstaclePolygons", [])))
    # Restrict to an explicit walkable room if units exist; never bridge two rooms
    # through an unlabelled wall. Unknown room categories are not routed.
    room_types = {"room", "office", "walkway", "hallway", "corridor", "conferenceroom", "lobby", "kitchen", "storage"}
    rooms = [polygon(u["polygon"]) for u in geom.get("units", []) if u.get("category", "room").lower() in room_types]
    check(not geom.get("units") or rooms, "no supported room categories")
    for u in geom.get("units", []):
        if u.get("category", "room").lower() not in room_types:
            blocks.append(polygon(u["polygon"]))
    for e in geom.get("mapElementList", []):
        shape = e.get("shapeType")
        if shape in ("MapWall", "MapWindow", "MapShelf", "MapTableFeature", "MapPillar", "Rect"):
            blocks.append(rectangle(e, center=shape in ("MapWall", "MapWindow")))
        else:
            check(shape in ("MapDoor", "MapOpening", "MapCross", "MapLabel", "MapConnector", "MapRoadPoint"),
                  "unsupported geometry element; review before routing")
    width, height = float(geom["width"]), float(geom["height"])
    check(0 < math.ceil(width / STEP) * math.ceil(height / STEP) <= 50_000, "unsupported map size")
    radius = STEP / 2 + 5
    def safe(x, y):
        def inside(polys):
            return any(p.contains(x, y) and p.boundary_dist(x, y) > radius for p in polys)
        return (inside(floors) and (not rooms or inside(rooms)) and not any(
            p.contains(x, y) or p.boundary_dist(x, y) <= radius for p in blocks))
    edges = defaultdict(list)
    for y in range(STEP // 2, math.ceil(height), STEP):
        for x in range(STEP // 2, math.ceil(width), STEP):
            for dx, dy in ((STEP, 0), (0, STEP)):
                b = (x + dx, y + dy)
                if b[0] < width and b[1] < height and safe(x + dx / 2, y + dy / 2):
                    edges[x, y].append(b)
                    edges[b].append((x, y))
    check(edges, "no safely connected walkable grid nodes")
    return edges


def generate_session(dst, edges, geom, seconds, seed, build=False):
    # Separate reproducible random streams so a changed field/missing region
    # cannot change the path or inertial samples in a paired comparison.
    route, inertial, magnetic = (random.Random(f"{seed}:{layer}") for layer in ("route", "imu", "mag"))
    p = route.choice(sorted(edges))
    q = route.choice(edges[p])
    yaw = math.atan2(q[0] - p[0], p[1] - q[1])  # clockwise from map up
    distance = 0.
    speed, cadence = route.uniform(94, 133), inertial.uniform(1.65, 2.05)
    bias = [magnetic.uniform(-12, 12) for _ in range(3)]
    gyro_bias = inertial.gauss(0, .003)
    field = geom["magField"]
    cell = field["cellCm"]
    cols = math.ceil(float(geom["width"]) / cell)
    samples, supported = seconds * HZ + 1, 0
    dst.mkdir(parents=True)
    with ExitStack() as stack:
        def writer(name, header):
            f = stack.enter_context((dst / name).open("x", encoding="utf-8", newline=""))
            w = csv.writer(f, lineterminator="\n")
            w.writerow(header.split(","))
            return w
        imu = writer("imu.csv", IMU)
        raw = writer("mag_raw.csv", "t_ms,mx,my,mz")
        if build:
            poses = writer("arkit_pose.csv", "t_ms,x_m,y_m,z_m,qx,qy,qz,qw,tracking,limited_reason")
            anchors = writer("anchors.csv", "t_ms,kind,map_x_cm,map_y_cm,ar_x_cm,ar_z_cm,heading_rad,note")
        else:
            truth = writer("truth.csv", "t_ms,x_cm,y_cm")
        for i in range(samples):
            t = 1_800_000_000_000 + i * 20
            if distance >= STEP:
                distance -= STEP
                prev, p = p, q
                straight = (2*p[0] - prev[0], 2*p[1] - prev[1])
                options = [b for b in edges[p] if b != prev] or [prev]
                q = straight if straight in options and route.random() < .80 else route.choice(options)
            f = distance / STEP
            x, y = [a + (b-a)*f for a, b in zip(p,q)]
            target = math.atan2(q[0]-p[0], p[1]-q[1])
            dyaw = max(-math.pi/HZ, min(math.pi/HZ, (target-yaw+math.pi) % (2*math.pi) - math.pi))
            yaw += dyaw
            phase = 2 * math.pi * cadence * i / HZ
            g, az = 9.80665, 1.65 * math.sin(phase)
            v = field["cells"][int(y // cell) * cols + int(x // cell)]
            # Advance even in an unobserved cell: restoring coverage later must
            # not shift the noise on subsequent common observations.
            noise = [magnetic.gauss(0, .4) for _ in range(3)]
            if v is not None:
                # HPMP stores invariants, NOT map XYZ. North is a synthetic azimuth.
                b = (-v[2]*math.sin(yaw), v[2]*math.cos(yaw), v[1])
                mag = [round(component + n, 3) for component, n in zip(b, noise)]
                raw.writerow([t] + [round(a+offset, 3) for a, offset in zip(mag, bias)])
                supported += 1
            else:
                mag = [0, 0, 0]  # invalid calibrated field; do not invent raw samples in holes
            imu.writerow([t, round(inertial.gauss(0,.05),4), round(.5*math.cos(phase)+inertial.gauss(0,.05),4),
                          round(g+az+inertial.gauss(0,.05),4), 0, 0, round(-dyaw*HZ+gyro_bias+inertial.gauss(0,.004),5),
                          *mag, 2 if v is not None else -1, 0, 0, 0, 0, -1, 0, 0, g])
            if build and i % 2 == 0:
                poses.writerow([t, round(x/100,5), 0, round(y/100,5), 0, 0, 0, 1, 2, 0])
                if i == 0:
                    anchors.writerow([t,"align",0,0,0,0,0,""])
                if i % (5*HZ) == 0 or i == samples-1:
                    anchors.writerow([t,"start" if i == 0 else "reanchor",round(x,3),round(y,3),round(x,3),round(y,3),"",""])
            if not build and i % 5 == 0:
                truth.writerow([t, round(x,3), round(y,3)])
            distance += speed / HZ
    (dst / "meta.json").write_text(json.dumps(dict(format_version=4, synthetic=True, camera=False, survey=build,
        mag_calibration="simulated", mag_bias_ut=bias)), encoding="utf-8")
    return dict(imu=samples, magnetic=supported, path_m=round(speed * seconds / 100, 2))


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--source", choices=("toy","office"), default="toy")
    ap.add_argument("--out", required=True, type=Path)
    ap.add_argument("--office-bundle", type=Path)
    ap.add_argument("--receipt-sha256")
    ap.add_argument("--walkers", type=int, default=3)
    ap.add_argument("--seconds", type=int, default=30)
    ap.add_argument("--seed", type=int, default=7)
    a = ap.parse_args()
    out = a.out.resolve()
    check(Path(tempfile.gettempdir()).resolve() in out.parents and
          not any(out.is_relative_to(p) for p in (ROOT, DATA.resolve())) and not out.exists(),
          "output must be a fresh directory under system temp, outside repository and hpass-data")
    check(a.walkers > 0 and a.seconds > 0 and a.walkers*a.seconds <= 20_000, "invalid run budget")
    check(a.source == "office" or not (a.office_bundle or a.receipt_sha256), "office options require office mode")
    geom = toy_map() if a.source == "toy" else load_office(a.office_bundle, a.receipt_sha256)
    edges = graph(geom)
    out.mkdir(exist_ok=False)
    if a.source == "toy":
        (out / "map.json").write_text(json.dumps({k:v for k,v in geom.items() if k != "magField"}), encoding="utf-8")
        generate_session(out/"build"/"build_000", edges, geom, max(60,a.seconds), f"{a.seed}:build", True)
    runs = [generate_session(out/"test"/f"walker_{i:03d}", edges, geom, a.seconds, f"{a.seed}:test:{i}")
            for i in range(a.walkers)]
    report = dict(source=a.source, seed=a.seed, walkers=a.walkers, seconds=a.seconds,
                  grid_nodes=len(edges), receipt_sha256=a.receipt_sha256, test=runs)
    (out / "manifest.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    print(json.dumps(report))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, zlib.error, struct.error) as exc:
        # Never echo an input path, data, address or credentials on failures.
        print("Simulation stopped. Check input trust, schema, walkability and fresh output path. "
              + type(exc).__name__, file=sys.stderr)
        sys.exit(2)
