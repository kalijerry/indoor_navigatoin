"""Exercise the CI adapter without Swift, credentials or a real dataset."""
from contextlib import redirect_stdout
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import HTTPError
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools" / "lab"))

import office_wall_replay as replay  # noqa: E402


class OfficeWallReplayTests(unittest.TestCase):
    def test_recorded_ui_is_optional_and_counts_frozen_dots_separately(self):
        with tempfile.TemporaryDirectory() as td:
            old, new = Path(td) / "old", Path(td) / "new"
            new.mkdir()
            self.assertIsNone(replay.published_ui_summary([old, new]))
            (new / "ui.csv").write_text(
                "t_ms,x_cm,y_cm,converged,loc_state,unc_cm,jump_reason\n"
                "1000,,,0,searching,,\n"
                "1100,100,200,1,tracking,50,\n"
                "1200,100,200,0,lost,50,\n"
                "1300,425,200,1,tracking,50,recovery_after_lost\n"
                "1400,435,200,1,coasting,60,\n"
                "1500,765,200,1,tracking,70,unknown\n", encoding="utf-8")
            stats = replay.published_ui_summary([old, new])
        self.assertEqual(stats["sessions"], 1)
        self.assertEqual(stats["shown_share"], 0.833)
        self.assertEqual(stats["converged_share"], 0.667)
        self.assertEqual(stats["states"]["lost"], 1)
        self.assertEqual(stats["jumps_gt_3m"], 2)
        self.assertEqual(stats["jump_reasons"], {"recovery_after_lost": 1, "unknown": 1})

    def test_first_fix_reports_elapsed_time_and_walked_distance(self):
        with tempfile.TemporaryDirectory() as td:
            track = Path(td) / "odo.csv"
            track.write_text("session,run,t_ms,ref_x,ref_y,odo_x,odo_y,est_x,est_y,converged\n"
                             "a,1,1000,,,0,0,,,0\n"
                             "a,1,1250,,,30,0,,,0\n"
                             "a,1,2000,,,30,40,200,200,1\n"
                             "a,2,900,,,0,0,,,0\n", encoding="utf-8")
            stats = replay.aggregate(track, {("a", 1), ("a", 2)})
        self.assertEqual(stats["tracks_with_fix"], 1)
        self.assertEqual(stats["median_first_fix_s"], 1)
        self.assertEqual(stats["median_first_fix_m"], 0.7)
        self.assertEqual(stats["report_share"], 0.25)

    def test_missing_secrets_are_a_successful_ci_skip(self):
        output = io.StringIO()
        with patch.dict(os.environ, {"HPASS_URL": "", "HPASS_KEY": ""}), redirect_stdout(output):
            self.assertIsNone(replay.main(["--prepare-only", "--format", "markdown"]))
        self.assertIn("skipped: no access", output.getvalue())

    def test_http_access_denied_and_service_errors_are_distinct(self):
        for status in (401, 403, 503):
            with self.subTest(status=status):
                output = io.StringIO()
                with patch.dict(os.environ, {"HPASS_URL": "office.invalid", "HPASS_KEY": "fixture-secret"}), \
                     patch.object(replay.urllib.request, "build_opener") as make_opener, redirect_stdout(output):
                    opener = make_opener.return_value
                    opener.open.side_effect = HTTPError("https://office.invalid", status, "private response", {}, None)
                    if status == 503:
                        with self.assertRaisesRegex(replay.ReplayError, "^Dataset endpoint returned HTTP 503$"):
                            replay.main(["--prepare-only", "--format", "markdown"])
                        self.assertEqual(output.getvalue(), "")
                    else:
                        self.assertIsNone(replay.main(["--prepare-only", "--format", "markdown"]))
                        self.assertIn("skipped: no access", output.getvalue())
                        with self.assertRaises(replay.DatasetAccessDenied):
                            replay.main(["--prepare-only"])
                    request = opener.open.call_args.args[0]
                    self.assertEqual(request.full_url, "https://office.invalid/api/datasets")
                    self.assertEqual(request.get_method(), "GET")
                    self.assertEqual(request.headers["Authorization"], "Bearer fixture-secret")
                    self.assertNotIn("private response", output.getvalue())
                    self.assertNotIn("fixture-secret", output.getvalue())

    def test_two_exact_revisions_and_an_aggregate_only_table(self):
        base, head = "a" * 40, "b" * 40
        archived = []
        packages = []

        def download(root, extra_live=()):
            self.assertEqual(list(extra_live), [])
            return root / "map.json", [root / "fixture-survey"], [root / "fixture-private-live"], []

        def git(argv, **kwargs):
            self.assertTrue(replay.PRIVATE_ENV.isdisjoint(kwargs["env"]))
            self.assertEqual(kwargs["stderr"], subprocess.DEVNULL)
            if argv[1] == "rev-parse":
                self.assertEqual(argv[-1][-9:], "^{commit}")
                return argv[-1][:-9] + "\n"
            self.assertEqual(argv[1:3], ["archive", "--format=zip"])
            commit = argv[3]
            archived.append(commit)
            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w") as z:
                z.writestr("ios/HPASSKit/Sources/hpass-eval/main.swift", commit)
            return buf.getvalue()

        def swift(argv, **kwargs):
            self.assertTrue(replay.PRIVATE_ENV.isdisjoint(kwargs["env"]))
            self.assertEqual(kwargs["env"]["SWIFT_DETERMINISTIC_HASHING"], "1")
            self.assertEqual(kwargs["stderr"], subprocess.STDOUT)
            self.assertEqual(argv[argv.index("--runs") + 1], "3")
            self.assertIn("--no-reference", argv)
            self.assertNotIn("--oracle-start", argv)
            package = Path(argv[argv.index("--package-path") + 1])
            commit = (package / "Sources/hpass-eval/main.swift").read_text(encoding="utf-8")
            packages.append(commit)
            track = Path(argv[argv.index("--odo-out") + 1])
            distance = 400 if commit == base else 100
            with track.open("w", encoding="utf-8") as out:
                out.write("session,run,ref_x,ref_y,odo_x,odo_y,est_x,est_y,converged\n")
                for run in range(1, 4):
                    out.write(f"fixture-private-live,{run},,,0,0,0,0,1\n")
                    out.write(f"fixture-private-live,{run},,,100,0,{distance},0,1\n")
            print("private Swift diagnostics", file=kwargs["stdout"])
            return subprocess.CompletedProcess(argv, 0)

        output = io.StringIO()
        with patch.dict(os.environ, {"HPASS_URL": "office.invalid", "HPASS_KEY": "fixture-secret"}), \
             patch.object(replay, "download_dev", side_effect=download), \
             patch.object(replay.shutil, "which", return_value="swift"), \
             patch.object(replay.subprocess, "check_output", side_effect=git), \
             patch.object(replay.subprocess, "run", side_effect=swift), redirect_stdout(output):
            replay.main(["--baseline", base, "--candidate", head, "--runs", "3", "--format", "markdown"])
        self.assertEqual(archived, [base, head])
        self.assertEqual(packages, [base, head])
        report = output.getvalue()
        self.assertIn("| Baseline (`aaaaaaaaaaaa`) | 3 | 4.000× | 100.0% |", report)
        self.assertIn("| Candidate (`bbbbbbbbbbbb`) | 0 | 1.000× | 100.0% |", report)
        for private in ("fixture-private-live", "fixture-survey", "fixture-secret", "private Swift diagnostics"):
            self.assertNotIn(private, report)


if __name__ == "__main__":
    unittest.main()
