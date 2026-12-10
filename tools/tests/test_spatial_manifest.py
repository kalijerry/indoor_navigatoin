"""CI golden site. No network, private files, Swift, or third-party packages."""
import copy
from contextlib import contextmanager
import io
import json
import math
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch
import uuid
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "research"))
from sim_twin import legacy_layers as legacy, office_receipt as receipts, spatial_manifest as manifest, toy_manifest as toy


@contextmanager
def scratch():
    # Match the PoC fixtures: inherit ACLs on managed Windows instead of requesting POSIX 0700.
    base = Path(tempfile.gettempdir()).resolve()
    root = base / ("hpass-manifest-test-" + uuid.uuid4().hex)
    root.mkdir()
    try:
        yield root
    finally:
        if root.resolve().parent != base:
            raise ValueError("unexpected temporary directory")
        shutil.rmtree(root)


class SpatialManifestTests(unittest.TestCase):
    def setUp(self):
        temp = scratch()
        self.root = temp.__enter__() / "toy"
        self.addCleanup(temp.__exit__, None, None, None)
        self.path = toy.write_site(self.root)
        self.doc = json.loads(self.path.read_bytes())
        self.g, self.m = self.doc["layers"]

    def read(self, **kw):
        return manifest.read_manifest(self.path, synthetic=True, **kw)[1]

    def change_manifest(self):
        self.path.write_text(json.dumps(self.doc), encoding="utf-8")

    def test_calibration_and_inverse_including_nonzero_height(self):
        l = self.doc["levels"][0]
        for x, y, h, expected in [(200, 100, 0, (3, 7, 3.1)), (17, 132, .8, (3.32, 5.17, 3.9)),
                                    (-100, 0, 1, (2, 4, 4.1))]:
            p = manifest.map_to_site(l, x, y, h)
            self.assertLess(math.dist(p, expected), .01)
            a, b, z = manifest.site_to_map(l, *expected)
            self.assertLess(math.dist((a, b, z*100), (x, y, h*100)), 1)
        v = (3, -5, 17)
        self.assertLess(math.dist(manifest.map_vector_to_site(l, *v), (-5, 3, 17)), 1e-9)
        self.assertLess(math.dist(manifest.site_vector_to_map(l, -5, 3, 17), v), 1e-9)
        base = dict(l, xyYawRad=0, zM=0, xyOffsetM=[0, 0])
        self.assertEqual(manifest.map_to_site(base, 125, 200, 1.7), (1.25, -2, 1.7))

    def test_mirrored_wrong_floor_collinear_and_wrong_units_fail(self):
        for edit in (lambda d: d["frame"].update(unit="cm"), lambda d: d["frame"].update(axes="right,down,up"),
                     lambda d: d["levels"][0].update(ordinal=0), lambda d: d["levels"][0].update(zM=0),
                     lambda d: d["levels"][0]["controls"][1].update(siteM=[1, 7, 3.1]),
                     lambda d: d["levels"][0]["controls"].__setitem__(2, d["levels"][0]["controls"][0])):
            d = copy.deepcopy(self.doc)
            edit(d)
            self.path.write_text(json.dumps(d), encoding="utf-8")
            with self.assertRaises(ValueError):
                self.read()

    def test_ar_scan_chain_nonzero_origins_and_local_ground(self):
        l = self.doc["levels"][0]
        align = dict(aRefX=25, aRefY=20, pRefX=200, pRefY=300, phi=math.pi/2)
        to_map = dict(aRefX=100, aRefY=200, pRefX=50, pRefY=300, phi=-math.pi/2)
        ar = (1.25, 1.3, -.8)
        site = (3, 7.5, 4.6)
        self.assertLess(math.dist(manifest.scan_to_site(l, align, to_map, ar, -.2), site), .01)
        self.assertLess(math.dist(manifest.site_to_scan(l, align, to_map, site, -.2), ar), .01)

    def test_geometry_only_and_full_consumers_share_one_reviewed_door(self):
        geom = self.read(only="G")["G"]
        full = self.read()
        self.assertEqual(geom, full["G"])
        by_id = {f["id"]: f for f in geom["features"]}
        door, = [f for f in by_id.values() if f["kind"] == "door"]
        self.assertEqual([by_id[k]["kind"] for k in door["connects"]], ["room", "room"])
        self.assertEqual(by_id[door["wallRef"]]["kind"], "wall")
        self.assertEqual(door["ends"], [[2, -.6], [2, -1.4]])
        shelf, = [f for f in by_id.values() if f["kind"] == "shelf"]
        for p, q in zip(shelf["outer"], [[.4, -.2], [.4, -.8], [.25, -.8], [.25, -.2]]):
            self.assertLess(math.dist(p, q), 1e-9)
        m = full["M"]
        self.assertEqual(m["grid"], dict(originXYm=[0, 0], colDir=[1, 0], rowDir=[0, -1], cellM=1, cols=4, rows=2))
        self.assertEqual((m["representation"], m["channels"], m["unit"]),
                         ("invariants-v1", ["total", "vertical", "horizontal"], "uT"))
        self.assertEqual(m["cells"], [dict(k=6, mean=[50, -40, 30], sigma=[1.5, 2, 1.75],
                                            state="unknown", support={"sessions": None})])
        (self.root / "toy.hpmp").unlink()
        self.assertEqual(self.read(only="G"), {"G": geom})

    def test_immutable_update_magnetic_only_and_rollback(self):
        before = {p: p.read_bytes() for p in self.root.iterdir()}
        old = self.read()
        self.doc["revision"] += 1
        self.m.update(toy.put(self.root, "m2.hpmp", toy.toy_package(before[self.root/"map_toy.json"], -4200)),
                      version=2, sources=["S3"])
        self.doc["sources"].append(dict(self.doc["sources"][1], id="S3", inputDigest=self.m["sha256"]))
        new = self.root / toy.put(self.root, "m2.json", self.doc)["uri"]
        _, changed = manifest.read_manifest(new, synthetic=True)
        self.assertEqual(old["G"], changed["G"])
        self.assertEqual(changed["M"]["cells"][0]["mean"][1], -42)
        self.assertEqual(old, self.read())
        self.assertEqual(before, {p: p.read_bytes() for p in before})

    def test_same_size_rescan_does_not_rebind_a_magnetic_layer(self):
        g = json.loads((self.root/"map_toy.json").read_bytes())
        g["mapElementList"].reverse()
        self.g.update(toy.put(self.root, "rescan.json", g), version=2)
        self.change_manifest()
        with self.assertRaisesRegex(ValueError, "dependency"):
            self.read()
        dep = self.m["requires"][0]
        dep["sha256"] = self.g["sha256"]
        self.change_manifest()
        with self.assertRaisesRegex(ValueError, "bindings for wrong map"):
            self.read()
        blob = (self.root / "rescan.json").read_bytes()
        t = legacy.new_identity_table(blob, "toy", "upper")
        self.g["bindings"] = toy.put(self.root, "new-ids.json", t)
        dep["bindingsSha256"] = self.g["bindings"]["sha256"]
        self.change_manifest()
        with self.assertRaisesRegex(ValueError, "embedded HPMP geometry"):
            self.read()

    def test_duplicate_bindings_and_false_door_wall_fail(self):
        for mode in ("duplicate", "wrong-wall"):
            t = json.loads((self.root/"bindings.json").read_bytes())
            if mode == "duplicate":
                t["ids"]["/units/1"] = t["ids"]["/units/0"]
            else:
                next(iter(t["reviewedDoors"].values()))["wallRef"] = t["ids"]["/mapElementList/2"]
            with self.assertRaises(ValueError):
                legacy.geometry_view((self.root/"map_toy.json").read_bytes(), t, "toy", self.doc["levels"][0])

    def test_reviewed_identity_survives_new_snapshot_and_reordering(self):
        before = self.read(only="G")["G"]["features"]
        table = json.loads((self.root/"bindings.json").read_bytes())
        g = json.loads((self.root/"map_toy.json").read_bytes())
        g["mapElementList"][0], g["mapElementList"][1] = g["mapElementList"][1], g["mapElementList"][0]
        new_blob = json.dumps({"data": json.dumps(g)}).encode()
        ids = table["ids"]
        a, b = "/mapElementList/0", "/mapElementList/1"
        ids[a], ids[b] = ids[b], ids[a]  # owner's explicit correspondence, not a proximity match
        table["mapSha256"] = legacy.sha(new_blob)
        after = legacy.geometry_view(new_blob, table, "toy", self.doc["levels"][0])["features"]
        doors = [next(f for f in features if f["kind"] == "door") for features in (before, after)]
        self.assertEqual(doors[0]["id"], doors[1]["id"])
        self.assertNotEqual(doors[0]["sourcePointer"], doors[1]["sourcePointer"])

    def test_two_floors_cannot_share_a_feature_id(self):
        l2 = copy.deepcopy(self.doc["levels"][0])
        l2.update(id="lower", ordinal=-1, zM=-2)
        for control in l2["controls"]:
            control["siteM"][2] = -2 + control["heightM"]
        self.doc["levels"].append(l2)
        g = json.loads((self.root/"map_toy.json").read_bytes())
        g["ordinal"] = -1
        raw = toy.put(self.root, "lower.json", g)
        table = legacy.new_identity_table((self.root/"lower.json").read_bytes(), "toy", "lower")
        layer = dict(self.g, **raw, id="G-lower", levelId="lower",
                     bindings=toy.put(self.root, "lower-ids.json", table))
        self.doc["layers"].append(layer)
        self.change_manifest()
        self.assertEqual(self.read()["G-lower"]["levelId"], "lower")
        table["ids"]["/units/0"] = json.loads((self.root/"bindings.json").read_bytes())["ids"]["/units/0"]
        layer["bindings"] = toy.put(self.root, "collision.json", table)
        self.change_manifest()
        with self.assertRaisesRegex(ValueError, "multiple layers"):
            self.read()

    def test_confined_uris_and_content_hash(self):
        blob = (self.root/"map_toy.json").read_bytes()
        for uri in ["../outside", "/absolute", "C:/other", "https://not-local", "sub\\other"]:
            with self.assertRaisesRegex(ValueError, "relative URI"):
                manifest.pinned(self.root, dict(uri=uri, sha256=legacy.sha(blob)))
        (self.root/"map_toy.json").write_bytes(blob+b" ")
        with self.assertRaisesRegex(ValueError, "digest mismatch"):
            self.read()

    def test_office_receipt_checked_before_package_is_opened(self):
        origin = self.doc["sources"][1]
        origin.update(kind="survey-set", receiptUri="receipt.json")
        (self.root / "toy.hpmp").unlink()
        self.change_manifest()
        with self.assertRaisesRegex(ValueError, "independent office receipt"):
            self.read()
        bad = dict(schema="office-build-receipt/1", dataset="office-v1", map_id=receipts.approved()[0],
                   source="local-dev-survey-build", sessions=["not-approved"], inputs_sha256={})
        origin["inputDigest"] = toy.put(self.root, "receipt.json", bad)["sha256"]
        self.change_manifest()
        with self.assertRaisesRegex(ValueError, "approved office build inputs"):
            self.read(receipt_pin=origin["inputDigest"])

    def test_bad_geometry_not_promoted(self):
        with self.assertRaisesRegex(ValueError, "self-intersecting"):
            legacy.ring([0, 0, 300, 200, 0, 200, 100, 0])
        with self.assertRaisesRegex(ValueError, "unsupported"):
            list(legacy.legacy_features({"mapElementList": [{"shapeType": "unknown"}]}))


class BuildReceiptTests(unittest.TestCase):
    def test_frozen_session_list_parameters_hashes_and_timestamp(self):
        mid, names = receipts.approved()
        a, b = "a"*64, "b"*64
        r = dict(schema="office-build-receipt/1", dataset="office-v1", map_id=mid, source="local-dev-survey-build",
                 sessions=names, inputs_sha256=dict.fromkeys(names, a), map_sha256=a, package_sha256=b,
                 report_sha256=a, builder=dict(tool="hpass-build", commit="0"*40, binary_sha256=b),
                 built_at="2026-12-10T12:00:00Z", parameters=receipts.parameters(mid, names))
        receipts.verify_receipt(r, geometry_sha=a, package_sha=b)
        for change in (dict(sessions=names[:-1]), dict(inputs_sha256={}), dict(map_sha256=b),
                       dict(package_sha256=a), dict(parameters=r["parameters"]+["--live", "x"]),
                       dict(built_at="2026-11-12")):
            with self.assertRaises(ValueError):
                receipts.verify_receipt(dict(r, **change), geometry_sha=a, package_sha=b)

    def test_staging_refuses_another_sessions_members(self):
        stream = io.BytesIO()
        with zipfile.ZipFile(stream, "w") as z:
            z.writestr("other/meta.json", "{}")
        with scratch() as d, self.assertRaisesRegex(ValueError, "unexpected session ZIP"):
            receipts.stage_zip(stream.getvalue(), Path(d), "toy", "map")

    def test_unavailable_builder_writes_no_receipt(self):
        mid, _ = receipts.approved()
        with scratch() as d, patch.object(receipts, "DATA", Path(d)), patch.object(sys, "platform", "win32"):
            p = Path(d) / f"map_{mid}.json"
            p.write_text("{}", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "7/7.*Darwin"):
                receipts.build(d, p)
            self.assertFalse((Path(d) / "twin").exists())
