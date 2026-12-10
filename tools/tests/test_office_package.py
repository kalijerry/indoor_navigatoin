"""Exercise the dispatch path without credentials, real survey data or a Swift toolchain."""
import io
import json
import os
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile
import zlib

TOOLS = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(TOOLS / "lab"), str(TOOLS / "research")]
import lab
from office_dataset import approved_surveys
from sim_twin import office_receipt as receipt


def survey(name, mid, purpose="build"):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        z.writestr(name + "/meta.json", json.dumps(dict(map_id=mid, survey=True, purpose=purpose)))
        z.writestr(name + "/quality.json", '{"kept": true}')
        for leaf in ("anchors.csv", "arkit_pose.csv", "imu.csv", "mag_raw.csv"):
            z.writestr(name + "/" + leaf, "fixture\n")
    return buf.getvalue()


class OfficePackageTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.work = Path(tmp.name).resolve() / "office-dev"
        self.mid, self.names = receipt.approved()
        self.zips = {n + ".zip": survey(n, self.mid) for n in self.names}
        self.geom = b'{"width": 100, "height": 100}'
        self.catalog = json.loads(lab.OFFICE_DATASET.read_bytes())
        self.listing = [r["file"] for r in self.catalog["sets"]["dev"] + self.catalog["sets"]["holdout"]]
        self.listing += ["ios_survey_20261109_000000.zip", "outside-catalog.zip"]
        self.exclude = []
        self.gets = []
        self.enterContext(patch.dict(os.environ, HPASS_URL="fixture.invalid", HPASS_TOKEN="fixture",
                                     HPASS_LAB_SALT="fixture"))
        self.enterContext(patch.object(lab, "_req", side_effect=self.request))

    def request(self, _url, _token, route):
        self.gets.append(route)
        if route == "/api/config/exclude":
            return json.dumps(self.exclude).encode()
        if route == "/api/sessions":
            return json.dumps([dict(key="sessions/" + n) for n in self.listing]).encode()
        if route == "/api/maps/" + self.mid:
            return self.geom
        # Any request for a non-dev session or a remote package fails the test.
        return self.zips[route.removeprefix("/api/sessions/")]

    def prepare(self):
        lab.prepare_private(self.work, office_package=True)

    def test_only_exact_dev_zips_and_standalone_map_are_fetched(self):
        self.prepare()
        self.assertCountEqual(self.gets, ["/api/config/exclude", "/api/sessions", "/api/maps/" + self.mid,
                                          *["/api/sessions/" + n for n in self.zips]])
        self.assertEqual({p.name: p.read_bytes() for p in self.work.iterdir()},
                         {**self.zips, f"map_{self.mid}.json": self.geom})
        with self.assertRaises(FileExistsError):  # never reuse stale staged data
            self.prepare()

    def test_incomplete_duplicate_or_excluded_index_fails_before_zip_get(self):
        first = self.names[0] + ".zip"
        for case in ("missing", "duplicate", "excluded", "bad-exclusions"):
            with self.subTest(case=case):
                self.listing = list(self.zips)
                self.exclude = []
                if case == "missing":
                    self.listing.remove(first)
                elif case == "duplicate":
                    self.listing.append(first)
                elif case == "excluded":
                    self.exclude = [self.names[0]]
                else:
                    self.exclude = {}
                self.gets.clear()
                with self.assertRaises(ValueError):
                    self.prepare()
                self.assertFalse(any("/api/sessions/" in p or "/api/maps/" in p for p in self.gets))
                self.work.rmdir()

    def test_catalog_conflict_or_accessory_day_fails_closed(self):
        self.catalog["sets"]["holdout"].append({"name": self.names[0]})
        with self.assertRaises(ValueError):
            approved_surveys(self.catalog)
        self.catalog["sets"]["holdout"].pop()
        row = next(r for r in self.catalog["sets"]["dev"] if r["name"] == self.names[0])
        row.update(name="ios_survey_20261109_000000", file="ios_survey_20261109_000000.zip")
        with self.assertRaises(ValueError):
            approved_surveys(self.catalog)

    def test_prepare_error_does_not_log_exception_and_never_skips_successfully(self):
        self.work.mkdir()
        for mode in ("backend-error", "no-credentials"):
            with self.subTest(mode=mode), patch.dict(os.environ, HPASS_TOKEN="" if mode == "no-credentials" else "fixture"):
                with patch.object(lab, "_req", side_effect=ValueError("SENSITIVE FIXTURE")) as get:
                    log = io.StringIO()
                    with redirect_stdout(log), redirect_stderr(log):
                        rc = lab.main(["prepare-private", "--office-package", "--work", str(self.work / mode)])
                    self.assertNotEqual(rc, 0)
                    self.assertNotIn("SENSITIVE FIXTURE", log.getvalue())
                    if mode == "no-credentials":
                        get.assert_not_called()
                    else:
                        get.assert_called_once()

    def test_non_build_survey_rejected(self):
        name = self.names[0]
        with self.assertRaisesRegex(ValueError, "unqualified survey"):
            receipt.stage_zip(survey(name, self.mid, "blind_test"), self.work.parent, name, self.mid)

    def build_fixture(self, *, wrong_cells=False):
        # Replace only Swift compilation/execution. Exercise real staging, receipt, readers and promotion.
        def compile_fixture(work):
            binary = work / "hpass-build"
            binary.write_bytes(b"fixture binary")
            return binary, "1" * 40

        def run_fixture(cmd, *, cwd, check, stdout, stderr):
            self.assertEqual(cmd[1:], receipt.parameters(self.mid, self.names))
            self.assertEqual((stdout, stderr), (receipt.subprocess.DEVNULL, receipt.subprocess.DEVNULL))
            field = struct.pack("<fffII6h", 100, 100, 100, 1, 0, 5000, -4000, 3000, 100, 100, 100)
            sections = [json.dumps({"id": self.mid}).encode(), self.geom, field, b"", b""]
            raw = b"HPMP\x01\x00" + b"".join(struct.pack("<I", len(s)) + s for s in sections)
            enc = zlib.compressobj(wbits=-15)
            blob = enc.compress(raw) + enc.flush()
            (cwd / "bundle.hpmp").write_bytes(blob)
            (cwd / "report.json").write_text(json.dumps(dict(mapId=self.mid, fieldCells=2 if wrong_cells else 1,
                packageBytes=len(blob), tests=[], quality=[{"name": n} for n in self.names])), encoding="utf-8")

        with patch.object(sys, "platform", "darwin"), patch.object(receipt.shutil, "which", return_value="swift"), \
                patch.object(receipt, "build_binary", side_effect=compile_fixture), \
                patch.object(receipt.subprocess, "run", side_effect=run_fixture), \
                patch.object(receipt.platform, "machine", return_value="arm64"):
            return receipt.build(self.work, self.work / f"map_{self.mid}.json", prepared_root=self.work)

    def test_verified_pair_only_and_receipt_binds_original_zip_bytes(self):
        self.prepare()
        p = self.build_fixture()
        self.assertEqual(p, self.work / "artifact/receipt.json")
        self.assertEqual({f.name for f in p.parent.iterdir()}, {"receipt.json", "bundle.hpmp"})
        r = json.loads(p.read_bytes())
        self.assertEqual(r["sessions"], self.names)
        self.assertEqual(r["inputs_sha256"], {n: receipt.sha(self.zips[n + ".zip"]) for n in self.names})
        self.assertEqual(r["builder"]["commit"], "1" * 40)
        self.assertEqual(r["runner"]["arch"], "arm64")
        receipt.verify_receipt(r, geometry_sha=receipt.sha(self.geom), package_sha=receipt.file_sha(p.with_name("bundle.hpmp")))

    def test_failed_magnetic_readback_does_not_publish_pair(self):
        self.prepare()
        with self.assertRaisesRegex(ValueError, "package/report field count mismatch"):
            self.build_fixture(wrong_cells=True)
        self.assertFalse((self.work / "artifact").exists())
