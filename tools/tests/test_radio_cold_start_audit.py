import contextlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
import radio_cold_start_audit as audit


HEADER = "session,run,t_ms,published,est_x,est_y,ref_x,ref_y\n"


class AuditTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)

    def track(self, name, rows):
        path = self.root / name
        path.write_text(HEADER + rows, encoding="utf-8")
        return path

    def test_exact_pair_keeps_the_unreported_denominator(self):
        base = self.track("left", "anon-walk,1,100,1,501,0,0,0\n"
                                  "anon-walk,1,200,1,200,0,0,0\n"
                                  "anon-walk,1,300,1,500,0,0,0\n")
        candidate = self.track("right", "anon-walk,1,100,0,0,0,0,0\n"
                                        "anon-walk,1,200,1,200,0,0,0\n"
                                        "anon-walk,1,300,0,,,0,0\n")
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(audit.main([str(base), str(candidate)]), 0)
        self.assertNotIn("anon-walk", output.getvalue())
        report = json.loads(output.getvalue())
        self.assertEqual(report["baseline"]["first_exported_publication"], {"wrong": 1})
        self.assertEqual(report["baseline"]["later_transitions"]["first_wrong_then_observed_near"], 1)
        self.assertEqual(report["candidate"]["truth_ticks"], 3)
        self.assertEqual(report["candidate"]["published_with_truth"], 1)
        self.assertEqual(report["candidate"]["first_exported_publication"], {"near": 1})
        self.assertEqual(report["changed_truth_tick_bands"],
                         {"intermediate_to_unpublished": 1, "wrong_to_unpublished": 1})

    def test_gap_jumps_and_missing_truth_are_not_reclassified(self):
        a = self.track("left", "a,1,0,1,0,0,,\n"
                               "a,1,20,1,400,0,0,0\n"
                               "a,1,25,0,,,0,0\n"
                               "a,1,30,1,800,0,0,0\n"
                               "a,2,0,0,,,0,0\n")
        result = audit.summarize(audit.load_track(a))
        self.assertEqual((result["routes"], result["route_seed_runs"]), (1, 2))
        self.assertEqual(result["first_exported_publication"], {"unscoreable": 1, "no_publication": 1})
        self.assertEqual(result["exported_report_jumps_over_3m"], {"adjacent_reports": 1, "after_gap": 1})

    def test_rejects_mismatches_and_malformed_data_without_echoing_rows(self):
        valid = audit.load_track(self.track("base", "a,1,100,1,0,0,0,0\n"))
        for rows in ("b,1,100,1,0,0,0,0\n", "a,1,101,1,0,0,0,0\n",
                     "a,1,100,1,0,0,1,0\n"):
            with self.assertRaises(audit.AuditError):
                audit.compare(valid, audit.load_track(self.track("variant", rows)))
        for rows in ("anon-walk,1,100,1,nan,0,0,0\n", "anon-walk,1,100,1,,,0,0\n",
                     "anon-walk,1,100,1,0,0,0,0\nanon-walk,1,100,1,0,0,0,0\n"):
            with self.assertRaises(audit.AuditError) as caught:
                audit.load_track(self.track("bad", rows))
            self.assertNotIn("anon-walk", str(caught.exception))
