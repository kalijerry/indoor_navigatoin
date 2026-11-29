import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
import survey_qa_replay as replay


def write_json(path, data):
    path.write_text(json.dumps(data), encoding="utf-8")


class SurveyQAReplayTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.private = Path(self.temporary.name)
        self.label = "site-abcdef"
        self.site = self.private / self.label
        self.builds = [self.add_session("build", f"private-build-{index}") for index in range(3)]
        (self.site / "map.json").write_text("{}", encoding="utf-8")
        self.manifest = {"label": self.label, "build": [build.name for build in self.builds]}
        write_json(self.private / "manifest.json", [self.manifest])

    def add_session(self, category, name, truth=False, raw=True):
        path = self.site / category / name
        path.mkdir(parents=True)
        (path / "imu.csv").write_text("t_ms\n1000\n", encoding="utf-8")
        if raw:
            (path / "mag_raw.csv").write_text("t_ms,x,y,z\n1000,23,10,42\n", encoding="utf-8")
        if truth:
            (path / "truth.csv").write_text("t_ms,x_cm,y_cm\n1000,10,20\n1100,11,20\n", encoding="utf-8")
        return path

    def test_pairs_commands_and_filters_all_sensitive_fields(self):
        write_json(self.builds[0] / "meta.json", {"mag_calibration_device": "private-device"})
        companion = self.add_session("office", "private-companion", truth=True)
        test = self.add_session("test", "private-survey", raw=False)
        self.manifest.update(office=[{"name": companion.name}], test=[test.name])
        write_json(self.private / "manifest.json", [self.manifest])
        commands = []

        def command(args, bias_on):
            commands.append((args[0], bias_on))

            def get(flag):
                return args[args.index(flag) + 1]

            if args[0] == "build-exe":
                verdict = {"grade": "green", "overlapM": 3, "conflicts": {"private-conflict": 7},
                           "vectorCheck": {"status": "agreement" if bias_on else "disagreement", "coverage": 0.5,
                                           "matchedCells": 6, "overlapM": 3, "residualUT": 2 if bias_on else 6,
                                           "perAxisResidualUT": [1, 2, 3]}}
                export = {"vectorFrame": replay.FRAME, "mapId": "private-map-id", "segments": [{
                    "id": "private-segment-id", "session": self.builds[0].name, "raw": [[1, 2, 3, 4, 5, 6, 7]],
                    "deleted": False, "driftM": 4, "verdict": verdict}]}
                report = {"fieldCells": 100, "coverage": 0.2, "warnings": ["private-warning"]}
                if bias_on:
                    report["samePlaceBias"] = {"attemptedSessions": 3, "appliedSessions": 1, "groups": [{
                        "reason": "accepted", "sessions": 1, "candidatePairs": 35, "supportPlaces": 9,
                        "withinSessionPairs": 35, "crossSessionPairs": 0, "heldOutCrossSessionPlaces": 0,
                        "heldOutPlaces": 3, "baselineMedianUT": 6, "correctedMedianUT": 2,
                        "device": "private-device", "bias": [1, 2, 3]}]}
                write_json(Path(get("--segments-out")), export)
                write_json(Path(get("--report")), report)
            else:
                self.assertIn("--oracle-start", args)
                self.assertIn("--no-ble", args)
                self.assertEqual(get("--map-build"), "production")
                self.assertEqual(get("--motion"), "pdr-imu")
                self.assertFalse(set(get("--build").split(",")) & set(get("--test").split(",")))
                write_json(Path(get("--json")), [{"session": Path(name).name, "errorsCm": [100] if bias_on else [900],
                                                   "refPoints": 2, "inMapShare": 0.6}
                                                  for name in get("--test").split(",")])
            return 0

        with patch.object(replay, "run_command", side_effect=command):
            out = replay.replay(self.private, "build-exe", "eval-exe", 1)
        self.assertEqual(out["status"], "completed")
        self.assertEqual(commands, [("build-exe", False), ("build-exe", True),
                                    ("eval-exe", False), ("eval-exe", True), ("eval-exe", False), ("eval-exe", True)])
        site = out["sites"][0]
        self.assertEqual(site["raw_sessions_with_device_identity"], 1)
        self.assertEqual(site["raw_sessions_without_device_identity"], 2)
        self.assertEqual(site["paired_routes"]["shared_segments"], 1)
        self.assertEqual(site["paired_routes"]["vector_status_changed"], 1)
        self.assertEqual(site["existing"]["routes"]["scalar_grade_by_vector_status"]["green"]["disagreement"], 1)
        self.assertEqual(site["same_place_bias"]["calibration"]["applied_sessions"], 1)
        groups = site["same_place_bias"]["calibration"]["held_out_diagnostics"]
        self.assertEqual(groups[0]["within_session_pairs"], 35)
        self.assertEqual(groups[0]["held_out_cross_session_places"], 0)
        self.assertEqual(site["localization"]["companion_truth"]["existing"]["wrong_fixes_over_5m"], 1)
        self.assertEqual(site["localization"]["companion_truth"]["same_place_bias"]["fix_share"], 0.5)
        self.assertEqual(site["localization"]["recorded_reference"]["reason"], "no_eligible_holdout")
        self.assertEqual(site["localization"]["survey_reference"]["paired_runs"], 1)
        self.assertNotIn("private-", json.dumps(out))

    def test_leave_one_out_has_no_training_overlap(self):
        folds = replay.localization_folds(self.site, self.manifest, self.builds)["survey_reference"]
        self.assertEqual(len(folds), 3)
        self.assertEqual([tests[0] for _, tests in folds], self.builds)
        for training, test in folds:
            self.assertEqual(set(training) | set(test), set(self.builds))
            self.assertFalse(set(training) & set(test))

    def test_single_timestamp_cannot_be_reported_as_independent_truth(self):
        test = self.add_session("test", "private-test")
        (test / "truth.csv").write_text("t_ms,x_cm,y_cm\n1000,10,20\n1000,30,40\n1100,NaN,20\n", encoding="utf-8")
        self.manifest["test"] = [test.name]
        folds = replay.localization_folds(self.site, self.manifest, self.builds)
        self.assertEqual(folds["recorded_reference"], [])
        self.assertEqual(folds["survey_reference"], [(self.builds, [test])])

    def test_build_failure_cannot_look_like_completed_replay(self):
        with patch.object(replay, "run_command", return_value=2):
            out = replay.replay(self.private, "build-exe", "eval-exe", 1)
        self.assertEqual(out["status"], "incomplete")
        self.assertEqual(out["sites"][0]["existing"], {"status": "build_failed", "exit": 2})
        self.assertEqual(out["sites"][0]["status"], "incomplete_build_pair")

    def test_missing_manifest_and_calibration_are_explicit(self):
        self.assertEqual(replay.replay(self.private / "missing", "build-exe", "eval-exe", 1)["status"], "unavailable")
        self.assertEqual(replay.bias_summary({})["status"], "diagnostics_unavailable")
        empty = {"samePlaceBias": {"attemptedSessions": 0, "appliedSessions": 0, "groups": []}}
        self.assertEqual(replay.bias_summary(empty)["status"], "not_attempted")
        legacy = {"segments": [{"id": "legacy", "session": "legacy", "deleted": False, "raw": [[0, 0, 50, 40]],
                                "verdict": {"grade": "gray", "overlapM": 0}}]}
        summary = replay.segment_summary(legacy)
        self.assertEqual(summary["map_axis_rows"], 0)
        self.assertEqual(summary["scalar_grade_by_vector_status"]["gray"]["unavailable"], 1)

    def test_localization_rejects_unpaired_reports(self):
        before = [{"session": "first"}]
        after = [{"session": "second"}]
        self.assertEqual(replay.paired_localization(before, after),
                         {"status": "unavailable", "reason": "unpaired_replay_reports"})

    def test_subprocess_gets_explicit_bias_switch_and_discards_output(self):
        command = [sys.executable, "-c", "import os, sys; print('private'); sys.exit(0 if "
                   "os.environ['HPASS_SAME_PLACE_BIAS'] == '1' else 1)"]
        self.assertEqual(replay.run_command(command, True), 0)
        self.assertEqual(replay.run_command(command, False), 1)


if __name__ == "__main__":
    unittest.main()
