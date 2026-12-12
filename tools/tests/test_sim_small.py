"""合成小场地数据集 sim_small.py：输出格式、地图（单元 / 门）、漂移、磁场统计量在合理范围。"""
from contextlib import redirect_stderr
import csv
import io
import json
import math
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools" / "bench"))

import sim_small  # noqa: E402


def rows(path):
    with path.open() as stream:
        return list(csv.DictReader(stream))


class SimSmallTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        storage = tempfile.TemporaryDirectory()
        cls.addClassCleanup(storage.cleanup)
        cls.out = Path(storage.name) / "pair"
        sim_small.main([str(cls.out), "--layout", "pair", "--drift", "phone", "--test-n", "2",
                        "--test-min-s", "20", "--test-max-s", "30", "--seed", "2"])

    def test_layout_and_map(self):
        m = json.loads((self.out / "map.json").read_text())
        self.assertEqual([u["id"] for u in m["units"]], ["R1", "R2"])
        doors = [e for e in m["mapElementList"] if e["shapeType"] == "MapDoor"]
        self.assertEqual(len(doors), 1)
        self.assertEqual(doors[0]["rotation"], 90)                # 竖墙上的门：宽沿 y
        self.assertEqual(len(m["floorPolygons"]), 3)              # 两间房 + 门洞

    def test_sessions_have_expected_files(self):
        man = json.loads((self.out / "manifest.json").read_text())
        self.assertEqual(len(man["build"]), 2)
        self.assertEqual(len(man["test"]), 2)
        for sid in man["build"]:
            d = self.out / "build" / sid
            for f in ("imu.csv", "mag_raw.csv", "arkit_pose.csv", "anchors.csv", "meta.json"):
                self.assertTrue((d / f).exists(), f)
            self.assertFalse((d / "truth.csv").exists())
        for sid in man["test"]:
            d = self.out / "test" / sid
            self.assertTrue((d / "truth.csv").exists())
            self.assertGreater(len(rows(d / "arkit_pose.csv")), 100)

    def test_truth_stays_inside_rooms_or_doors(self):
        m = json.loads((self.out / "map.json").read_text())
        rects = [(p[0], p[1], p[4], p[5]) for p in m["floorPolygons"]]
        for sid in json.loads((self.out / "manifest.json").read_text())["test"]:
            for r in rows(self.out / "test" / sid / "truth.csv"):
                x, y = float(r["x_cm"]), float(r["y_cm"])
                self.assertTrue(any(x0 - 1 <= x <= x1 + 1 and y0 - 1 <= y <= y1 + 1 for x0, y0, x1, y1 in rects), (x, y))

    def test_door_routes_stay_inside_floor_for_every_room_pair(self):
        for layout in ("office", "pair"):
            rooms, doors, _, _ = sim_small.layout(layout)
            rects = [room[1:] for room in rooms] + [door[2] for door in doors]
            graph = sim_small.room_graph(rooms, doors, through_doors=True)
            for a, x0, y0, _, _ in rooms:
                for b, _, _, x1, y1 in rooms:
                    if a == b:
                        continue
                    path = sim_small.route(graph, a, b)
                    self.assertTrue(path)
                    points = [(x0 + 60, y0 + 60), *path, (x1 - 60, y1 - 60)]
                    for (x, y), (xx, yy) in zip(points, points[1:]):
                        # Rectangle membership is constant between consecutive edge crossings.
                        cuts = {0, 1}
                        for left, top, right, bottom in rects:
                            if x != xx:
                                cuts.update((u - x) / (xx - x) for u in (left, right) if min(x, xx) < u < max(x, xx))
                            if y != yy:
                                cuts.update((v - y) / (yy - y) for v in (top, bottom) if min(y, yy) < v < max(y, yy))
                        cuts = sorted(cuts)
                        for lo, hi in zip(cuts, cuts[1:]):
                            t = (lo + hi) / 2
                            p, q = x + (xx - x) * t, y + (yy - y) * t
                            self.assertTrue(any(l <= p <= r and u <= q <= v for l, u, r, v in rects),
                                            (layout, a, b, p, q))
        rooms, doors, _, _ = sim_small.layout("office")
        legacy = sim_small.room_graph(rooms, doors)
        self.assertEqual(sim_small.route(legacy, "R4", "R5"), [(550, 1430), (1450, 1430)])

    def test_right_handed_wide_lanes_keep_both_splits_on_floor(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sim_small.main([tmp, "--layout", "office", "--drift", "imu", "--right-handed-imu",
                            "--build-n", "2", "--test-n", "1", "--lane-cm", "1000",
                            "--test-min-s", "25", "--test-max-s", "30"])
            manifest = json.loads((root / "manifest.json").read_text())
            self.assertEqual(manifest["path_model"], "door_approach_v1")
            polygons = json.loads((root / "map.json").read_text())["floorPolygons"]
            for group, leaf in (("build", "arkit_pose.csv"), ("test", "truth.csv")):
                for sid in manifest[group]:
                    d = root / group / sid
                    self.assertEqual(json.loads((d / "meta.json").read_text())["path_model"], manifest["path_model"])
                    for row in rows(d / leaf):
                        if group == "build":
                            x, y = float(row["x_m"]) * 100, float(row["z_m"]) * 100
                        else:
                            x, y = float(row["x_cm"]), float(row["y_cm"])
                        self.assertTrue(any(p[0] <= x <= p[4] and p[1] <= y <= p[5] for p in polygons),
                                        (group, sid, x, y))

    def test_phone_drift_is_short(self):
        """phone 漂移：里程计走的路比真值短（尺度均值 0.82）"""
        for sid in json.loads((self.out / "manifest.json").read_text())["test"]:
            d = self.out / "test" / sid
            tr = [(float(r["x_cm"]), float(r["y_cm"])) for r in rows(d / "truth.csv")]
            po = [(float(r["x_m"]) * 100, float(r["z_m"]) * 100) for r in rows(d / "arkit_pose.csv")]
            L = lambda p: sum(math.dist(a, b) for a, b in zip(p, p[1:]))
            self.assertLess(L(po) / L(tr), 1.0)
            self.assertGreater(L(po) / L(tr), 0.55)

    def test_field_statistics_look_like_an_office(self):
        import random
        rooms, _, w, h = sim_small.layout("office")
        f = sim_small.Field(random.Random(1), rooms)
        tot = sorted(math.sqrt(sum(v * v for v in f.at(x, y))) for x in range(100, 1800, 50) for y in range(100, 2000, 50))
        p5, p95 = tot[len(tot) // 20], tot[len(tot) * 19 // 20]
        self.assertGreater(p5, 15)
        self.assertLess(p95, 90)
        self.assertGreater(p95 - p5, 15)                          # 有足够起伏才能匹配

    def test_right_handed_imu_agrees_with_pose_and_field_across_turn(self):
        # Walk south, then east. In ENU this is a positive quarter turn.
        track = sim_small.sample([(0, 0, 0), (0, 100, 0), (100, 100, 0)], None, speed_cm_s=100)
        field = SimpleNamespace(at=lambda x, y: (3, 4, -44))
        clean = SimpleNamespace(gauss=lambda mean, sigma: mean)
        with tempfile.TemporaryDirectory() as dst:
            def generate(**kwargs):
                sim_small.write_session(dst, track, field, clean, (0, 0, 0), [], [], None, {}, **kwargs)
                with (Path(dst) / "imu.csv").open() as stream:
                    imu = list(csv.DictReader(stream))
                with (Path(dst) / "mag_raw.csv").open() as stream:
                    raw = list(csv.DictReader(stream))
                return imu, raw

            old, _ = generate()
            imu, raw = generate(right_handed_imu=True)
            self.assertEqual(len(imu), 101)
            self.assertEqual(len(raw), 201)
            self.assertEqual(float(imu[0]["mx"]), -3)
            self.assertEqual(float(old[0]["mx"]), 3)
            self.assertAlmostEqual(sum(float(r["gz"]) for r in old) / 50, -math.pi / 2, places=5)
            self.assertAlmostEqual(sum(float(r["gz"]) for r in imu) / 50, math.pi / 2, places=5)
            for i, row in enumerate(imu):
                yaw = 2 * math.atan2(float(row["qz"]), float(row["qw"]))
                if i:
                    self.assertEqual(int(row["t_ms"]) - int(imu[i - 1]["t_ms"]), 20)
                    self.assertAlmostEqual(math.remainder(yaw - previous, math.tau), float(row["gz"]) / 50, places=5)
                previous = yaw
                self.assertEqual(row["t_ms"], raw[2 * i]["t_ms"])
                for axis in ("mx", "my", "mz"):
                    self.assertEqual(row[axis], raw[2 * i][axis])
                x, y = float(row["mx"]), float(row["my"])
                self.assertAlmostEqual(x * math.cos(yaw) - y * math.sin(yaw), 3, delta=0.001)
                self.assertAlmostEqual(x * math.sin(yaw) + y * math.cos(yaw), 4, delta=0.001)

    def test_right_handed_imu_is_explicit_and_recorded_in_both_splits(self):
        with tempfile.TemporaryDirectory() as dst:
            args = [dst, "--layout", "pair", "--build-n", "1", "--test-n", "1", "--lane-cm", "1000",
                    "--test-min-s", "1", "--test-max-s", "2", "--right-handed-imu"]
            with redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit):
                sim_small.main(args)
            self.assertIn("requires --drift imu", err.getvalue())
            sim_small.main([*args, "--drift", "imu"])
            manifest = json.loads((Path(dst) / "manifest.json").read_text())
            self.assertIs(manifest["right_handed_imu"], True)
            for group in ("build", "test"):
                meta = Path(dst) / group / manifest[group][0] / "meta.json"
                self.assertIs(json.loads(meta.read_text())["right_handed_imu"], True)
            self.assertNotIn("right_handed_imu", json.loads((self.out / "manifest.json").read_text()))
            self.assertNotIn("path_model", json.loads((self.out / "manifest.json").read_text()))


if __name__ == "__main__":
    unittest.main()
