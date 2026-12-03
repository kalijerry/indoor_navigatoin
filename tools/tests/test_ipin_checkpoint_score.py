import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from zipfile import ZipFile


CLI = Path(__file__).resolve().parents[1] / "bench/ipin_checkpoint_score.py"
HEADER = "trial\tapp_seconds\tlon_deg\tlat_deg\tfloor\tpublished\n"
ZIP_PREFIX = "2025_IPIN_Competition_Track03/03 Evaluation/GT"


class CheckpointScoreTests(unittest.TestCase):
    def invoke(self, predictions, truth="1.00,0,0,2,1\n", *, extra=()):
        with tempfile.TemporaryDirectory() as tmp:
            archive = Path(tmp) / "source.zip"
            prediction_file = Path(tmp) / "predictions.tsv"
            with ZipFile(archive, "w") as bundle:
                for trial in ("03", "04"):
                    bundle.writestr(f"{ZIP_PREFIX}/GT_IPIN2025_T3_ScoringTrial{trial}.csv", truth)
            prediction_file.write_text(predictions, encoding="utf-8")
            return subprocess.run(
                [sys.executable, str(CLI), "--archive", str(archive), "--predictions", str(prediction_file), *extra],
                check=False, capture_output=True, text=True,
            )

    def test_picks_latest_causal_report_including_exact_time(self):
        result = self.invoke(HEADER + "03\t0.80\t0\t0\t1\t1\n03\t1.01\t0\t0\t2\t1\n04\t1.00\t0\t0\t2\t1\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        reports = json.loads(result.stdout)["trials"]
        self.assertEqual(reports["03"]["floor_correct_checkpoints"], 0)
        self.assertEqual(reports["03"]["horizontal_p90_m"], 0)
        self.assertEqual(reports["03"]["floor_penalized_p75_m"], 15)
        self.assertEqual(reports["04"]["floor_accuracy_all"], 1)

    def test_explicit_dropout_blocks_fallback_even_with_fresh_old_report(self):
        result = self.invoke(HEADER + "03\t0.90\t0\t0\t2\t1\n03\t0.95\t\t\t\t0\n03\t1.01\t0\t0\t2\t1\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        trial = json.loads(result.stdout)["trials"]["03"]
        self.assertEqual(trial["covered_checkpoints"], 0)
        self.assertIsNone(trial["horizontal_p50_m"])
        self.assertIsNone(trial["floor_accuracy_on_covered"])

    def test_staleness_limit_and_non_evaluation_rows(self):
        truth = "0.80,0,0,2,0\n1.00,0,0,2,1\n2.00,0,0,2,2\n"
        result = self.invoke(HEADER + "03\t0.25\t0\t0\t2\t1\n03\t1.249999\t0\t0\t2\t1\n", truth)
        self.assertEqual(result.returncode, 0, result.stderr)
        trial = json.loads(result.stdout)["trials"]["03"]
        self.assertEqual(trial["checkpoints"], 2)
        self.assertEqual(trial["covered_checkpoints"], 1)
        self.assertEqual(trial["coverage"], 0.5)

    def test_no_coordinates_or_path_on_malformed_report(self):
        result = self.invoke(HEADER + "03\t0.99\t123.456\t999\t2\t1\n")
        self.assertEqual(result.returncode, 2)
        self.assertFalse(result.stdout)
        self.assertEqual(result.stderr, "Invalid prediction row 2.\n")

    def test_duplicate_times_and_invalid_age_fail_closed(self):
        row = "03\t0.75\t0\t0\t2\t1\n"
        self.assertEqual(self.invoke(HEADER + row + row).returncode, 2)
        self.assertEqual(self.invoke(HEADER, extra=("--max-age-s", "nan")).returncode, 2)

    def test_quantiles_from_separate_covered_checkpoints(self):
        truth = "1,0,0,2,1\n2,0,0,2,2\n3,0,0,2,3\n"
        result = self.invoke(HEADER + "03\t1\t0\t0\t2\t1\n03\t2\t0.001\t0\t2\t1\n03\t3\t0.002\t0\t2\t1\n", truth)
        self.assertEqual(result.returncode, 0, result.stderr)
        trial = json.loads(result.stdout)["trials"]["03"]
        self.assertAlmostEqual(trial["horizontal_p50_m"], 111.195, places=3)
        self.assertAlmostEqual(trial["horizontal_p90_m"], 222.390, places=3)


if __name__ == "__main__":
    unittest.main()
