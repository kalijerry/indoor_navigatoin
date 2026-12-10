"""Only synthetic poses, maps and verdicts; the Python CI never needs a session ZIP."""
import io
import json
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch
import uuid
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ar_survey_summaries as ar


def encoded(obj):
    return json.dumps(obj).encode()


def survey(n=0):
    name = f"ios_survey_20261112_{120000+n:06d}"
    return dict(name=name, file=name+".zip", map_id="office", kind="survey",
                reference="survey_anchor_registered", arkit_time_shift_s=.5, registration_segments=[
                    dict(t0Ms=1000, t1Ms=6001, grade="green", deleted=False,
                         pivotX=0, pivotY=0, rotDeg=0, dx=0, dy=0)])


def manifest(rows):
    return dict(id="office-v1", status="approved", map={"map_id": "office"},
                excluded=[], sets={"dev": rows})


class Summaries(unittest.TestCase):
    def setUp(self):
        self.floor = dict(width=700, height=100, frameId="test", floorName="floor", ordinal=0,
                          geometryVersion=7, originOffsetCm=[0, 0], floorPolygons=[[0,0,700,0,700,100,0,100]],
                          obstaclePolygons=[], mapElementList=[])
        self.grid = ar.Grid(self.floor, "office")
        self.row = survey()
        self.meta = dict(survey=True, purpose="build", map_id="office", start_ms=1000, end_ms=6000,
                         map_frame_id="test", map_geometry_version=7, map_origin_offset_cm=[0, 0])
        self.q = dict(kept=True, score=80, droppedSpansMs=[])
        self.pose = [[500+100*i, i/10, 0, 2] for i in range(51)]

    def files(self):
        poses = "t_ms,x_m,z_m,tracking\n" + "".join(",".join(map(str, r))+"\n" for r in self.pose)
        anchors = ("t_ms,kind,map_x_cm,map_y_cm,ar_x_cm,ar_z_cm,heading_rad,note\n"
                   "1000,start,50,50,0,0,,\n6000,reanchor,550,50,500,0,,\n")
        return {"anchors.csv": anchors.encode(), "arkit_pose.csv": poses.encode(),
                "quality.json": encoded(self.q), "meta.json": encoded(self.meta)}

    def review(self, r=None, f=None):
        r = self.row if r is None else r
        _, audit = ar.summarize(r, self.files() if f is None else f, self.grid, None)
        return dict(walkID=r["name"], sourceID=audit["sourceID"], gridID=self.grid.key["gridID"],
                    buildID="synthetic-1", biasEvidenceID="synthetic-bias-log", kept=True,
                    excluded=False, independentAnchors=True,
                    retainedMs=[[1000, 6000]], biasValidMs=[[1000, 6000]])

    def run_one(self, **changes):
        review = self.review()
        review.update(changes)
        return ar.summarize(self.row, self.files(), self.grid, review)

    def test_projection_and_edit_applied_once(self):
        e = self.row["registration_segments"][0]
        e.update(dx=100, grade="gray")
        s, a = self.run_one()
        self.assertEqual(s["coveredCells"], [1, 2, 3, 4, 5, 6])
        self.assertEqual(a["fragments"][0]["points"][0], [1000, 150, 50])
        self.assertEqual(s["capturedAtMs"], 1000)
        self.assertEqual(a["totalFrames"], 51)
        self.assertEqual(a["normalFrames"], 51)
        self.assertEqual(len(a["sourceID"]), 64)
        self.assertEqual(a["fragments"][0]["anchorMs"], 1000)
        e.update(rotDeg=180, pivotX=300, pivotY=50, dx=0)
        s, a = self.run_one()
        self.assertAlmostEqual(a["fragments"][0]["points"][0][1], 550)

    def test_local_cuts_do_not_change_whole_walk_denominator(self):
        for p in self.pose[15:25]:  # all of cell 2
            p[3] = 1
        self.q["droppedSpansMs"] = [[3500, 4400]]  # all of cell 3, expanded device window
        s, a = self.run_one(biasValidMs=[[1000, 1400], [2500, 6000]], retainedMs=[[1000, 4499], [5500, 6000]])
        self.assertEqual(s["coveredCells"], [0, 5])
        self.assertAlmostEqual(s["normalShare"], 41/51)
        self.assertEqual(a["cutFrames"], dict(biasUnverified=10, arNotNormal=10, qualityDrop=10, notRetained=10))
        self.assertEqual(len(a["fragments"][0]["points"]), 5)

    def test_no_bridge_over_unsampled_cut_gap_and_reset(self):
        self.q["droppedSpansMs"] = [[1040, 1060]]
        del self.pose[2:4]  # another break (300 ms)
        self.pose[-4][1] += 2  # reset without a new reviewed anchor
        s, a = self.run_one()
        self.assertTrue(s["kept"])
        self.assertEqual([r["firstPoseRow"] for r in a["fragments"][:3]], [0, 1, 2])
        self.assertGreater(a["cutFrames"]["resetWithoutNewAnchor"], 0)

    def test_heading_cannot_derive_orientation_through_tracking_loss(self):
        f = self.files()
        f["anchors.csv"] = (b"t_ms,kind,map_x_cm,map_y_cm,ar_x_cm,ar_z_cm,heading_rad,note\n"
                            b"1000,start,50,50,0,0,,\n1100,heading,60,50,10,0,1.5707963268,\n")
        def cells():
            return ar.summarize(self.row, f, self.grid, self.review(f=f))[0]["coveredCells"]
        self.assertIn(2, cells())
        self.pose[5][3] = 1
        f["arkit_pose.csv"] = self.files()["arkit_pose.csv"]
        self.assertEqual(cells(), [])

    def test_red_yellow_deleted_likely_wrong_and_missing_edits(self):
        for change in [dict(grade="yellow"), dict(grade="red"), dict(deleted=True),
                       dict(likelyWrong=True), dict(grade="unknown")]:
            with self.subTest(change=change):
                self.row = survey()
                self.row["registration_segments"][0].update(change)
                self.assertEqual(self.run_one()[0]["coveredCells"], [])
        self.row["registration_segments"] = []
        self.assertIn("notRegistered", self.run_one()[1]["reasons"])

    def test_partial_edit_boundary_and_stale_verdict(self):
        original = self.review()
        a = self.row["registration_segments"][0]
        b = dict(a, t0Ms=3500, deleted=True)
        a["t1Ms"] = 3500
        self.row["registration_segments"].append(b)
        self.assertIn("staleReview", ar.summarize(self.row, self.files(), self.grid, original)[1]["reasons"])
        s, audit = self.run_one()
        self.assertEqual(s["coveredCells"], [0, 1, 2])
        self.assertEqual(audit["cutFrames"]["editedOut"], 26)

    def test_room_mask_and_no_cross_wall_credit(self):
        # A thin wall *within* cell 1, between its centre and the sample. Do not borrow its centre.
        self.floor["mapElementList"] = [dict(shapeType="MapWall", x=130, y=50, width=4, height=100)]
        self.floor["obstaclePolygons"] = [[400,0,500,0,500,100,400,100]]
        self.grid = ar.Grid(self.floor, "office")
        self.assertNotIn(4, self.grid.targets)
        self.assertIsNone(self.grid.hit((110, 50)))
        self.assertEqual(self.grid.hit((160, 50)), 1)
        s, _ = self.run_one()
        self.assertNotIn(4, s["coveredCells"])

    def test_unknown_or_conflicting_quality_bias_and_build_fail_closed(self):
        for kwargs in [dict(kept=False), dict(excluded=True), dict(independentAnchors=False),
                       dict(biasEvidenceID=None), dict(biasValidMs=[]), dict(retainedMs=[]),
                       dict(biasValidMs=[[1200,1100]])]:
            with self.subTest(kwargs=kwargs):
                self.assertFalse(self.run_one(**kwargs)[0]["coveredCells"])
        self.q["kept"] = False
        self.assertIs(self.run_one()[0]["kept"], False)
        self.q["kept"] = True
        self.meta["quality_kept"] = False
        self.assertIs(self.run_one()[0]["kept"], False)
        del self.meta["quality_kept"]
        del self.q["score"]
        self.assertIsNone(self.run_one()[0]["score"])
        f = self.files()
        del f["quality.json"]
        self.assertFalse(ar.summarize(self.row, f, self.grid, self.review(f=f))[0]["coveredCells"])

    def test_blind_live_test_unfinished_and_wrong_frame(self):
        for meta in [dict(rewalk={"walk_kind": "blind"}), dict(rewalk={"walk_kind": "base", "recording_issue":"x"}),
                     dict(live=True), dict(purpose="test"), dict(in_progress=True), dict(map_id="other"),
                     dict(map_geometry_version=8), dict(map_origin_offset_cm=[10, 0]), dict(map_frame_id="other")]:
            with self.subTest(meta=meta):
                self.meta.update(meta)
                self.assertFalse(self.run_one()[0]["coveredCells"])
                self.setUp()
        before = self.review()
        self.floor["ordinal"] = 1
        self.grid = ar.Grid(self.floor, "office")
        self.assertIn("staleReview", ar.summarize(self.row, self.files(), self.grid, before)[1]["reasons"])

    def test_missing_tracking_denominator_is_not_zero_share(self):
        f = self.files()
        for data in [b"t_ms,tracking\n", b"t_ms,x_m,z_m\n1,0,0\n", f["arkit_pose.csv"] + b"7000,1,1,9\n"]:
            with self.subTest():
                snapshot = ar.generate(manifest([self.row]), self.grid, lambda r: dict(f, **{"arkit_pose.csv": data}),
                                       {}, 6000, 5000)
                self.assertEqual(snapshot["summaries"], [])
                self.assertIsNone(snapshot["audit"][0]["normalFrames"])
                self.assertIsNone(snapshot["coverage"])

    def test_allowlist_precedes_file_access(self):
        forbidden = [dict(self.row, kind="live"), dict(survey(2), name="ios_survey_20261109_120000",
                     file="ios_survey_20261109_120000.zip"), survey(3)]
        m = manifest([*forbidden, self.row])
        m["excluded"] = [dict(name=forbidden[-1]["name"])]
        m["sets"]["holdout"] = [survey(4)]
        opened = []
        def read(row):
            opened.append(row["name"])
            return self.files()
        ar.generate(m, self.grid, read, {}, 6000, 5000)
        self.assertEqual(opened, [self.row["name"]])
        for bad in [dict(self.row, file="other.zip"), dict(self.row, name="../other"), self.row]:
            with self.assertRaises(ValueError):
                ar.approved_rows(manifest([self.row, bad]))

    def test_coverage_thresholds_dedup_age_and_reproducibility(self):
        rows = [survey(i) for i in range(3)]
        reviews = {r["name"]: self.review(r) for r in rows}
        reviews[rows[2]["name"]]["retainedMs"] = [[1000, 1400]]
        def build(rows, now, age):
            return ar.generate(manifest(rows), self.grid, lambda _: self.files(), reviews, now, age)
        snapshot = build(rows, 6000, 5000)
        self.assertEqual(snapshot["coverage"], dict(uncovered=1, thin=5, coveredWell=1))
        self.assertEqual(snapshot, build(rows[::-1], 6000, 5000))
        self.assertEqual(build(rows, 6000, 4999)["coverage"]["uncovered"], 7)
        self.assertEqual(build(rows, 999, 5000)["coverage"]["uncovered"], 7)
        self.q["score"] = 79
        for r in rows:
            reviews[r["name"]] = self.review(r)
        self.assertEqual(build(rows, 6000, 5000)["coverage"]["uncovered"], 7)
        self.q["score"] = 80
        for p in self.pose[:11]:
            p[3] = 1
        for r in rows:
            reviews[r["name"]] = self.review(r)
        self.assertEqual(build(rows, 6000, 5000)["coverage"]["uncovered"], 7)

    def test_source_unavailable_not_published_and_zip_identity(self):
        with self.assertRaises(ValueError):
            ar.generate(manifest([self.row]), self.grid, lambda _: {}, {}, 6000, 5000)
        with self.assertRaises(ValueError):
            ar.publish(ar.REPO / "tmp", {})
        with io.BytesIO() as data:
            with zipfile.ZipFile(data, "w") as z:
                z.writestr("another-walk/meta.json", "{}")
            with self.assertRaises(ValueError):
                ar.zip_inputs(data, self.row["name"])

    def test_cli_reads_only_named_zip_and_replaces_snapshot_on_revocation(self):
        # All inputs and outputs here are synthetic and disposable.
        root = Path(tempfile.gettempdir()) / ("ar-synthetic-" + uuid.uuid4().hex)
        root.mkdir()
        self.addCleanup(shutil.rmtree, root)
        split = root / "split.json"
        split.write_bytes(encoded(manifest([self.row])))
        floor = root / "map_office.json"
        floor.write_bytes(encoded(self.floor))
        with zipfile.ZipFile(root/self.row["file"], "w") as z:
            for leaf, data in self.files().items():
                z.writestr(self.row["name"] + "/" + leaf, data)
        (root/"unlisted.zip").write_bytes(b"not a ZIP; must never be accessed")
        review = root / (self.row["name"] + ".json")
        review.write_bytes(encoded(self.review()))
        argv = ["generator", "--sessions", str(root), "--map", str(floor), "--reviews", str(root),
                "--out", str(root/"out"), "--now-ms", "6000", "--max-age-ms", "5000"]
        with patch.object(ar, "MANIFEST", split), patch.object(sys, "argv", argv), patch("builtins.print"):
            ar.main()
            path = root / "out" / "survey-path-snapshot.json"
            first = path.read_bytes()
            self.assertEqual(json.loads(first)["coverage"]["thin"], 6)
            ar.main()
            self.assertEqual(first, path.read_bytes())
            review.write_bytes(encoded(dict(self.review(), kept=False)))
            ar.main()
            self.assertEqual(json.loads(path.read_bytes())["coverage"]["uncovered"], 7)
            last = path.read_bytes()
            (root/self.row["file"]).unlink()
            with self.assertRaises(FileNotFoundError):
                ar.main()
            self.assertEqual(path.read_bytes(), last)
