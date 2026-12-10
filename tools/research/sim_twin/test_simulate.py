"""Black-box tests: synthetic inputs only; generated bundles stay in a temporary directory."""
import csv
import hashlib
import json
import math
from pathlib import Path
import runpy
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import uuid
import zlib


CLI = Path(__file__).with_name("simulate.py")
IMU = "t_ms,ax,ay,az,gx,gy,gz,mx,my,mz,mag_acc,qw,qx,qy,qz,heading_deg,gvx,gvy,gvz".split(",")


def run_cli(out, *args):
    return subprocess.run(
        [sys.executable, "-B", str(CLI), "--out", str(out), *args],
        capture_output=True, text=True, timeout=60,
    )


def rows(path):
    with path.open(encoding="utf-8", newline="") as f:
        return list(csv.DictReader(f))


def temporary_root(register_cleanup):
    # Inherit the temp directory's ACL on Windows (0700 can lock out a sandbox token).
    base = Path(tempfile.gettempdir()).resolve()
    root = base / ("hpass-sim-test-" + uuid.uuid4().hex)
    root.mkdir()
    def cleanup():
        if root.resolve().parent != base:
            raise ValueError("unexpected temporary directory")
        shutil.rmtree(root)
    register_cleanup(cleanup)
    return root


def tiny_package():
    geometry = {"width": 200, "height": 100, "mapElementList": []}
    field = struct.pack("<fffII6h", 200, 100, 100, 1, 1, 5000, -4000, 3000, 150, 200, 175)
    sections = [b'{"id":"toy-floor","origin":"cloud"}', json.dumps(geometry).encode("ascii"), field, b"", b""]
    plain = b"HPMP\x01\x00" + b"".join(struct.pack("<I", len(s)) + s for s in sections)
    compressor = zlib.compressobj(wbits=-15)
    return compressor.compress(plain) + compressor.flush()


class MagneticLayerTests(unittest.TestCase):
    def test_sparse_hpmp_preserves_missing_support_sign_and_units(self):
        decode = runpy.run_path(str(CLI))["decode_hpmp"]
        layer = decode(tiny_package())["magField"]
        self.assertEqual(layer["cells"], [None, [50.0, -40.0, 30.0]])
        self.assertEqual(layer["sigma"], [None, [1.5, 2.0, 1.75]])

    def test_office_receipt_accepts_only_pinned_package_from_approved_surveys(self):
        root = temporary_root(self.addCleanup)
        data = root / "fake-data"
        bundle = data / "local-build"
        bundle.mkdir(parents=True)
        catalog = root / "docs/datasets/office-v1.json"
        catalog.parent.mkdir(parents=True)
        good, other = "ios_survey_20261112_010101", "ios_survey_20261112_020202"
        dev = dict(name=good, kind="survey", reference="survey_anchor_registered", map_id="toy-floor")
        catalog.write_text(json.dumps(dict(id="office-v1", status="approved", map={"map_id":"toy-floor"},
                                           sets={"dev":[dev]})), encoding="utf-8")
        package = bundle / "bundle.hpmp"
        original = tiny_package()
        package.write_bytes(original)
        receipt = dict(dataset="office-v1", map_id="toy-floor", source="local-dev-survey-build",
                       package_sha256=hashlib.sha256(original).hexdigest())
        def fixture_pin(session):
            payload = json.dumps(dict(receipt, sessions=[session])).encode("utf-8")
            (bundle / "receipt.json").write_bytes(payload)
            return hashlib.sha256(payload).hexdigest()
        read = runpy.run_path(str(CLI))["load_office"]
        # Both the catalogue and the private data root point to the synthetic fixture.
        with patch.dict(read.__globals__, {"ROOT":root, "DATA":data}):
            pin = fixture_pin(good)
            self.assertEqual(read(bundle, pin)["magField"]["cells"][1], [50, -40, 30])
            package.write_bytes(original + b"!")
            with self.assertRaisesRegex(ValueError, "digest mismatch"):
                read(bundle, pin)
            package.unlink()  # An unlisted survey must be rejected before package access.
            with self.assertRaisesRegex(ValueError, "unapproved"):
                read(bundle, fixture_pin(other))


class ToyTwinTests(unittest.TestCase):
    args = ("--source", "toy", "--seed", "41", "--walkers", "2", "--seconds", "30")

    @classmethod
    def setUpClass(cls):
        cls.root = temporary_root(cls.addClassCleanup)
        cls.out = cls.root / "toy"
        result = run_cli(cls.out, *cls.args)
        if result.returncode:
            raise RuntimeError(result.stderr)

    def test_sensor_contract_and_reference_isolation(self):
        toy = runpy.run_path(str(CLI))["toy_map"]()
        cell = toy["magField"]["cellCm"]
        build = self.out / "build" / "build_000"
        self.assertTrue(rows(build / "anchors.csv"))
        self.assertTrue(rows(build / "arkit_pose.csv"))
        for session in sorted((self.out / "test").iterdir()):
            self.assertFalse((session / "arkit_pose.csv").exists())
            self.assertFalse((session / "anchors.csv").exists())
            self.assertNotIn(b"\r", (session / "imu.csv").read_bytes())  # Swift loader splits on LF.
            imu = rows(session / "imu.csv")
            self.assertEqual(list(imu[0]), IMU)
            times = [int(r["t_ms"]) for r in imu]
            self.assertEqual({b - a for a, b in zip(times, times[1:])}, {20})
            self.assertGreaterEqual(times[-1] - times[0], 29_980)
            for r in imu:
                self.assertEqual(float(r["heading_deg"]), -1)
                self.assertTrue(all(math.isfinite(float(r[k])) for k in IMU))
                self.assertAlmostEqual(math.hypot(*(float(r[k]) for k in IMU[-3:])), 9.81, delta=0.2)
            raw = rows(session / "mag_raw.csv")
            self.assertEqual([int(r["t_ms"]) for r in raw], times)
            # At the known first grid node, a level phone's yaw changes horizontal
            # components, but not horizontal magnitude or signed vertical field.
            start = rows(session / "truth.csv")[0]
            k = int(float(start["y_cm"]) // cell) * math.ceil(toy["width"] / cell) + int(float(start["x_cm"]) // cell)
            _, bz, bh = toy["magField"]["cells"][k]
            mx, my, mz = (float(imu[0][key]) for key in ("mx", "my", "mz"))
            self.assertAlmostEqual(mz, bz, delta=2)
            self.assertAlmostEqual(math.hypot(mx, my), bh, delta=2)
            bias = json.loads((session / "meta.json").read_bytes())["mag_bias_ut"]
            for key, component, offset in zip(("mx", "my", "mz"), (mx, my, mz), bias):
                self.assertAlmostEqual(float(raw[0][key]) - component, offset, delta=.002)

    def test_path_respects_toy_floor_and_obstacle(self):
        paths = []
        for session in sorted((self.out / "test").iterdir()):
            ref = rows(session / "truth.csv")
            self.assertEqual(list(ref[0])[:3], ["t_ms", "x_cm", "y_cm"])
            path = [(float(r["x_cm"]), float(r["y_cm"])) for r in ref]
            ts = [int(r["t_ms"]) for r in ref]
            self.assertEqual({b - a for a, b in zip(ts, ts[1:])}, {100})
            for x, y in path:
                self.assertTrue(0 <= x <= 1200 and 0 <= y <= 800)
                self.assertFalse(500 < x < 700 and 200 < y < 600)
            ds = [math.dist(p, q) for p, q in zip(path, path[1:])]
            self.assertGreater(sum(ds), 100)  # Exercise actual motion.
            self.assertLess(max(ds), 40)  # No teleports between samples (4 m/s).
            paths.append(path)
        self.assertEqual(len(paths), 2)
        self.assertNotEqual(paths[0], paths[1])

    def test_reproducible_without_overwriting_previous_run(self):
        filename = Path("test/walker_000/imu.csv")
        before = (self.out / filename).read_bytes()
        result = run_cli(self.out, *self.args)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.out / filename).read_bytes(), before)
        other = self.root / "repeat"
        result = run_cli(other, *self.args)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((other / filename).read_bytes(), before)

    def test_magnetic_coverage_does_not_change_path_or_inertial_sensors(self):
        sim = runpy.run_path(str(CLI))
        geom = sim["toy_map"]()
        edges = sim["graph"](geom)
        known, missing = self.root / "known", self.root / "missing"
        sim["generate_session"](known, edges, geom, 15, "paired")
        cells = geom["magField"]["cells"]
        geom["magField"]["cells"] = [None] * len(cells)
        sim["generate_session"](missing, edges, geom, 15, "paired")
        self.assertEqual((known / "truth.csv").read_bytes(), (missing / "truth.csv").read_bytes())
        def motion(path):
            return [row[:7] + row[11:] for row in
                    (line.split(b",") for line in (path / "imu.csv").read_bytes().splitlines())]
        self.assertEqual(motion(known), motion(missing))
        self.assertGreater(len(rows(known / "mag_raw.csv")), 0)
        self.assertEqual(rows(missing / "mag_raw.csv"), [])
        self.assertTrue(all(r["mag_acc"] == "-1" for r in rows(missing / "imu.csv")))

    def test_office_mode_requires_explicit_provenance(self):
        destination = self.root / "no-office"
        result = run_cli(destination, "--source", "office")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(destination.exists())


if __name__ == "__main__":
    unittest.main()
