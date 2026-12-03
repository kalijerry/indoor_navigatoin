"""Use synthetic UI and reference frames only; no replay credentials required."""

import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))

import office_wall_replay as replay
from office_recorded_ui_entry import recorded_ui_entry


HEADER = "t_ms,x_cm,y_cm,converged,loc_state,unc_cm,jump_reason,wall_recovery\n"
POLYGON = [(0, -150), (500, -150), (500, 150), (0, 150)]
REFERENCE = [(t, (-50 if t < 5000 else 50, 0)) for t in range(4000, 8250, 250)]


class RecordedUIEntryTests(unittest.TestCase):
    def score(self, contents, reference=REFERENCE, polygon=POLYGON, crop_entry_times=None, metadata=None):
        with TemporaryDirectory() as temp:
            session = Path(temp)
            if contents is not None:
                (session / "ui.csv").write_text(contents, encoding="utf-8")
            if metadata is not None:
                (session / "meta.json").write_text(metadata, encoding="utf-8")
            return recorded_ui_entry(
                session, reference, polygon, entry_times=replay.labeled_entry_times,
                strict_crossing=replay.strict_room_crossing, first_crossing=replay.first_room_crossing,
                crop_entry_times=crop_entry_times,
            )

    def test_capture_start_requires_explicit_review_mode_and_never_copies_metadata(self):
        rows = HEADER + "4800,-50,0,1,tracking,60,,\n5000,50,0,1,tracking,60,,\n"
        cases = ((None, "unknown"), ("{broken", "unknown"), ("[]", "unknown"),
                 ('{"review_start":"auto","visual_fixes":9}', "unknown"),
                 ('{"purpose":"review","review_start":"unrecognized"}', "unknown"),
                 ('{"purpose":"review","review_start":"auto","app_version":"do-not-copy"}',
                  "review_magnetic_auto"),
                 ('{"purpose":"review","review_start":"visual","visual_fixes":0}', "review_visual"))
        for metadata, label in cases:
            with self.subTest(label=label):
                score = self.score(rows, metadata=metadata)
                self.assertEqual(score.pop("capture_start"), label)
                self.assertNotIn("do-not-copy", json.dumps(score))
                self.assertEqual(score["streams"]["visible"]["matched"], 1)

    def test_finite_visible_lost_dot_is_not_tracking(self):
        score = self.score(HEADER + "4800,-72,0,0,lost,120,,,\n5000,42,0,1,tracking,60,,\n"
                           .replace("120,,,", "120,,"))
        self.assertTrue(score["available"])
        self.assertEqual(score["entries"], 1)
        visible, tracking = (score["streams"][name] for name in ("visible", "tracking_converged"))
        self.assertEqual((visible["finite_ticks"], visible["matched"], visible["observed"]), (2, 1, 1))
        self.assertEqual(tracking["finite_ticks"], 1)
        self.assertEqual(tracking["crossing_outcomes"], {"no_pre_entry_report": 1})
        self.assertNotIn("4800", json.dumps(score))
        self.assertNotIn("-72", json.dumps(score))

    def test_explicit_hidden_or_nonfinite_tick_blocks_crossing(self):
        for x, y in (("", ""), ("nan", "0"), ("inf", "0"), ("42", "")):
            with self.subTest(x=x, y=y):
                score = self.score(HEADER + "4700,-50,0,1,tracking,60,,\n"
                                   f"4800,{x},{y},0,lost,,,\n"
                                   "5000,50,0,1,tracking,60,,\n")
                for result in score["streams"].values():
                    self.assertEqual(result["matched"], 0)
                    self.assertEqual(result["observed"], 1)
                    self.assertEqual(result["crossing_outcomes"], {"reporting_gap": 1})

    def test_coasting_is_visible_but_breaks_tracking_continuity(self):
        score = self.score(HEADER + "4700,-50,0,1,tracking,60,,\n4800,-30,0,1,coasting,60,,\n"
                           "5000,50,0,1,tracking,60,,\n")
        self.assertEqual(score["streams"]["visible"]["matched"], 1)
        self.assertEqual(score["streams"]["tracking_converged"]["crossing_outcomes"], {"reporting_gap": 1})

    def test_duplicate_tick_dropped_and_decreasing_log_unavailable(self):
        visible = "4700,-50,0,1,tracking,60,,\n4800,-30,0,1,tracking,60,,\n"
        score = self.score(HEADER + visible + "4800,-40,0,1,tracking,60,,\n"
                           "4800,-30,0,1,tracking,60,,\n5000,50,0,1,tracking,60,,\n")
        self.assertEqual(score["streams"]["visible"]["crossing_outcomes"], {"reporting_gap": 1})
        self.assertEqual(self.score(HEADER + visible + "4799,50,0,1,tracking,60,,\n"),
                         {"available": False, "reason": "invalid_order"})

    def test_elapsed_gap_never_interpolates(self):
        score = self.score(HEADER + "4499,-50,0,1,tracking,60,,\n5000,50,0,1,tracking,60,,\n")
        self.assertEqual(score["streams"]["visible"]["crossing_outcomes"], {"reporting_gap": 1})

    def test_missing_log_unknown_timestamp_and_truth_unavailable(self):
        valid = HEADER + "4700,-50,0,1,tracking,60,,\n"
        for contents, reference, reason in (
                (None, REFERENCE, "missing_log"), (HEADER, REFERENCE, "empty_log"),
                ("broken_header\n", REFERENCE, "invalid_log"),
                (valid.replace("4700", "private"), REFERENCE, "invalid_log"),
                (valid, [], "missing_truth"), (valid.replace("4700", "9000"), REFERENCE, "no_truth_overlap")):
            with self.subTest(reason=reason):
                self.assertEqual(self.score(contents, reference), {"available": False, "reason": reason})

    def test_crop_groups_use_same_visit_timestamp_and_keep_phone_gap_rules(self):
        reference = [(t, (50 if 5000 <= t < 7000 or t >= 10000 else -50, 0))
                     for t in range(4000, 13250, 250)]
        rows = HEADER + ("4800,-50,0,1,tracking,60,,\n5000,50,0,1,tracking,60,,\n"
                         "9800,-50,0,1,tracking,60,,\n9900,-30,0,1,coasting,60,,\n"
                         "10000,50,0,1,tracking,60,,\n")
        result = self.score(rows, reference, crop_entry_times=(10000,))
        table = result.pop("crop_eligibility")
        self.assertEqual(result, self.score(rows, reference))
        self.assertEqual(table, {
            "available": True,
            "eligible": {"visual_entries": 1, "streams": {
                "visible": {"matched": 1, "observed": 1},
                "tracking_converged": {"matched": 0, "observed": 1},
            }},
            "not_eligible": {"visual_entries": 1, "streams": {
                "visible": {"matched": 1, "observed": 1},
                "tracking_converged": {"matched": 1, "observed": 1},
            }},
        })
        self.assertNotIn("10000", json.dumps(table))
        self.assertNotIn("9900", json.dumps(table))
        self.assertNotIn("trial-", json.dumps(table))

    def test_empty_and_mismatched_crop_membership_are_distinct(self):
        rows = HEADER + "4800,-50,0,1,tracking,60,,\n5000,50,0,1,tracking,60,,\n"
        no_crop = self.score(rows, crop_entry_times=())["crop_eligibility"]
        self.assertTrue(no_crop["available"])
        self.assertEqual(no_crop["eligible"]["visual_entries"], 0)
        self.assertEqual(no_crop["not_eligible"]["streams"]["visible"], {"matched": 1, "observed": 1})
        wrong_crop = self.score(rows, crop_entry_times=(99999,))
        self.assertEqual(wrong_crop.pop("crop_eligibility"), {"available": False, "reason": "crop_truth_mismatch"})
        self.assertEqual(wrong_crop, self.score(rows))

    def test_unpublished_ticks_do_not_establish_continuous_outside(self):
        rows = "".join(f"{t},-50,0,1,tracking,60,,\n" if t != 5250 else f"{t},,,0,lost,,,\n"
                       for t in range(4250, 8001, 250))
        self.assertEqual(self.score(HEADER + rows)["streams"]["visible"]["crossing_outcomes"],
                         {"no_crossing_sparse_reports": 1})


if __name__ == "__main__":
    unittest.main()
