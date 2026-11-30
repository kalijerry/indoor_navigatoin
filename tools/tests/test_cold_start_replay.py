import csv
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
import cold_start_replay as replay


def rectangle(name, x0, y0, x1, y1):
    return replay.polygon(name, [x0, y0, x1, y0, x1, y1, x0, y1])


def line(cm=3000):
    return replay.Reference([(t, t / 10, 0.0) for t in range(0, cm * 10 + 1, 100)])


def trial(ref=None, mode="cold", start=0):
    ref = ref or line()
    session = replay.Session("route-fake", "independent", Path("."), (ref,), 0, ref.times[-1])
    return replay.Trial("window-1", session, ref, mode, start, ref.times[-1])


class ColdStartScoringTests(unittest.TestCase):
    def test_public_ilc_uses_union_walkability_and_preserves_private_rooms(self):
        ilc = SimpleNamespace(label="public/ilc-imu")
        office = SimpleNamespace(label="private/site-123456/sealed-companion")
        self.assertEqual(replay.geometry_flags(ilc), ())
        self.assertEqual(replay.geometry_flags(ilc, legacy_ilc_rooms=True), ("--rooms",))
        self.assertEqual(replay.geometry_flags(office), ("--rooms",))
        self.assertEqual(replay.geometry_flags(office, legacy_ilc_rooms=True), ("--rooms",))
        self.assertNotIn("--rooms", replay.BASIC_FLAGS)
        self.assertNotIn("--no-walkable", replay.BASIC_FLAGS)

    def test_retrieval_diagnostics_count_only_current_eligible_updates(self):
        mode = trial()
        update = replay.Update(10000, None, sequence_handoff=False, sequence_endpoint_count=28123,
                               sequence_retrieval_status="budget_blocked", sequence_retrieval_method="none")
        scored = replay.score_trial(mode, [update], lambda _: True)
        summary = replay.summarize_acquisition([scored])
        self.assertEqual(summary["sequence_retrieval_at10"], {
            "n": 1, "sessions": 1, "status": {"budget_blocked": 1}, "method": {"none": 1},
            "endpoints": {"n": 1, "median": 28123, "p90": 28123},
        })
        self.assertNotIn("sequence_retrieval_at20", summary)
        self.assertFalse(scored["within1m_at10"])

    def test_search_cost_deduplicates_repeated_track_rows(self):
        score = replay.score_trial(trial(), [
            replay.Update(8000, None, sequence_search=(1, 180000, 12.5)),
            replay.Update(9000, None, sequence_search=(1, 180000, 12.5)),
            replay.Update(10000, None, sequence_search=(2, 200000, 20.0)),
        ], lambda _: True)
        costs = replay.summarize_acquisition([score])["sequence_search_cost"]
        self.assertEqual(costs["queries"], 2)
        self.assertEqual(costs["max_poses"], 200000)
        self.assertEqual(costs["elapsed_ms"]["p95"], 20.0)

    def test_handoff_filter_estimate_does_not_count_as_a_public_fix(self):
        scored = replay.score_trial(trial(), [replay.Update(10000, None, sequence_handoff=True,
                                                            filter_estimate=(1000, 0))], lambda _: True)
        self.assertTrue(scored["sequence_handoff_at10"])
        self.assertTrue(scored["handoff_estimate_within1m_at10"])
        self.assertFalse(scored["within1m_at10"])
        self.assertTrue(scored["nofix10"])

    def test_exact_arc_length_uses_past_state_and_includes_endpoint_wrong(self):
        ref = replay.Reference([(0, 0.0, 0.0), (10000, 995.0, 0.0), (10100, 1015.0, 0.0),
                                (20000, 1999.0, 0.0), (20100, 2019.0, 0.0)])
        score = replay.score_trial(trial(ref), [replay.Update(10000, (1000, 0)), replay.Update(10030, (0, 0)),
                                                 replay.Update(20000, (1499.5, 0))], lambda _: True)
        self.assertEqual(ref.at_distance(1000), (10025, (1000.0, 0.0)))
        self.assertTrue(score["unique10"])
        self.assertTrue(score["wrong20"])
        self.assertFalse(score["nofix10"])
        self.assertEqual(score["post_first_correct_error_m"]["n"], 3)

    def test_endpoint_holding_can_be_wrong_even_when_all_prior_frames_were_in_range(self):
        score = replay.score_trial(trial(), [replay.Update(19999, (1499.95, 0.0))], lambda _: True)
        self.assertTrue(score["wrong20"])

    def test_early_wrong_publish_and_lost_at_checkpoint_are_both_counted(self):
        score = replay.score_trial(trial(), [replay.Update(1000, (601.0, 0)), replay.Update(9990, None)], lambda _: False)
        self.assertTrue(score["wrong20"])
        self.assertFalse(score["active10"])
        self.assertFalse(score["nofix10"])
        self.assertFalse(score["start_map_supported"])
        self.assertEqual(score["first_fix_m"], 1)

    def test_strict_five_meter_boundary(self):
        score = replay.score_trial(trial(), [replay.Update(20000, (1500, 0))], lambda _: True)
        self.assertFalse(score["wrong20"])

    def test_short_and_censored_eligible_denominators_are_independent(self):
        score = replay.score_trial(trial(line(1500)), [], lambda _: True)
        self.assertTrue(score["eligible10"])
        self.assertFalse(score["eligible20"])
        self.assertTrue(score["nofix10"])
        self.assertIsNone(score["wrong20"])
        self.assertEqual(score["first_fix_censored_m"], 15)
        self.assertIsNone(replay.first_fix_km([score]))

    def test_causal_hold_expires_and_later_publication_does_not_fill_checkpoint(self):
        score = replay.score_trial(trial(), [replay.Update(9400, (990, 0)), replay.Update(10001, (1000, 0))], lambda _: True)
        self.assertFalse(score["active10"])
        self.assertFalse(score["nofix10"])

    def test_reacquisition_resets_distance_and_requires_matched_pre_loss_active(self):
        loss = trial(line(4000), "reacquisition", 12000)
        before = replay.score_trial(loss, [replay.Update(11990, (1200, 0)), replay.Update(12100, None, True),
                                           replay.Update(13000, (1300, 0))], lambda _: True)
        after = replay.score_trial(loss, [replay.Update(12100, None, True), replay.Update(13000, (1300, 0))], lambda _: True)
        self.assertTrue(before["active_before_loss"])
        self.assertFalse(after["active_before_loss"])
        self.assertAlmostEqual(before["first_fix_m"], 0.9)
        result = replay.evaluate_acquisition([{**before, "seed": 1}], [{**after, "seed": 1}], "reacquisition")
        self.assertEqual(result["all_injected_attempts"], 1)
        self.assertEqual(result["matched_pre_loss_active_attempts"], 0)
        self.assertEqual(result["pre_loss_active"]["existing"]["count"], 1)

    def test_controlled_loss_requires_both_pre_loss_fixes_to_be_correct(self):
        loss = trial(line(4000), "recovery_controlled", 12000)
        baseline = replay.score_trial(loss, [replay.Update(11990, (1200, 0)), replay.Update(12000, None, True),
                                             replay.Update(13000, (1300, 0))], lambda _: True)
        candidate = replay.score_trial(loss, [replay.Update(11990, (0, 0)), replay.Update(12000, None, True),
                                              replay.Update(13000, (1300, 0))], lambda _: True)
        self.assertTrue(baseline["pre_loss_correct"])
        self.assertFalse(candidate["pre_loss_correct"])
        result = replay.evaluate_acquisition([{**baseline, "seed": 1}], [{**candidate, "seed": 1}], "recovery_controlled")
        self.assertEqual(result["matched_pre_loss_active_attempts"], 1)
        self.assertEqual(result["matched_pre_loss_correct_attempts"], 0)
        result = replay.evaluate_acquisition([{**baseline, "seed": 1}], [{**baseline, "seed": 1}], "recovery_controlled")
        self.assertEqual(result["matched_pre_loss_correct_attempts"], 1)
        self.assertEqual(result["candidate"]["first_reacquired_within3m"], 1)

    def test_controlled_warm_prior_uses_contiguous_reference_and_map_bounds(self):
        ref = line()
        session = trial(ref).session
        modes = [mode for _, mode, _, _ in replay.choose_trials(session, 1, (1, 1))]
        self.assertIn("reacquisition", modes)
        self.assertNotIn("recovery_controlled", modes)

    def test_session_bootstrap_reports_cluster_count_instead_of_seed_count(self):
        pairs = [({"session": label, "unique10": False}, {"unique10": label == "route-a"})
                 for label in ("route-a", "route-b") for _ in range(10)]
        comparison = replay.paired_interval(pairs, "unique10")
        self.assertEqual(comparison["sessions"], 2)
        self.assertEqual(comparison["delta"], 0.5)
        self.assertEqual(comparison["ci90"], [0, 1])


class GeometryAndWorkflowTests(unittest.TestCase):
    def test_sealed_office_uses_only_frozen_members_and_full_map(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            site = root / "private" / "site-abc123"
            site.mkdir(parents=True)
            map_path = site / "map.json"
            map_path.write_text("{}")
            (site.parent / "manifest.json").write_text(json.dumps([{
                "label": site.name, "build": ["training", "later"], "office": ["sealed", "exploration"]
            }]))
            args = SimpleNamespace(work=root, office_site=site.name, sealed_office_builds=["training"],
                                   sealed_office_sessions=["sealed"])
            mask = object()
            with patch.object(replay, "private_mask", return_value=(mask, "approved")):
                [cohort] = list(replay.discover(args))
            self.assertEqual(cohort.map_path, map_path)
            self.assertIs(cohort.mask, mask)
            self.assertEqual(cohort.build, (site / "build" / "training",))
            self.assertEqual(cohort.tests, (site / "office" / "sealed",))

    def test_sealed_office_does_not_fall_back_to_exploration(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / "eval"
            binary.touch()
            split = root / "sealed.json"
            split.write_text(json.dumps({"build": ["training"], "test": ["sealed"]}))
            report = root / "report.json"
            args = ["--work", str(root), "--eval", str(binary), "--out", str(report),
                    "--sealed-office-manifest", str(split), "--office-corridor", str(root / "mask.json")]
            with patch.object(replay, "evaluator") as evaluator:
                self.assertEqual(replay.main(args), 1)
                evaluator.assert_not_called()
            result = json.loads(report.read_text())
            self.assertEqual(result["stage"], "sealed_office")
            self.assertEqual(len(result["sealed_office_manifest_sha256"]), 64)
            self.assertEqual([item["reason"] for item in result["cohorts"]], ["prepared_sealed_office_missing"])
            self.assertEqual(len(result["sealed_missing_metrics"]), 4)

    def test_corridor_clips_segment_that_crosses_gap_despite_inside_endpoints(self):
        mask = replay.CorridorMask([[rectangle("a", 0, -50, 1000, 50)], [rectangle("b", 2000, -50, 3000, 50)]])
        ref = replay.Reference([(0, 500.0, 0.0), (100, 2500.0, 0.0)])
        pieces = list(mask.clip(ref))
        self.assertEqual([part.distances[-1] for part in pieces], [500, 500])
        self.assertEqual([part.times for part in pieces], [[0, 25], [75, 100]])

    def test_geojson_mask_respects_holes_and_band_uses_authored_width(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "mask.geojson"
            path.write_text(json.dumps({"type": "Polygon", "coordinates": [
                [[0, -100], [2000, -100], [2000, 100], [0, 100], [0, -100]],
                [[900, -50], [1100, -50], [1100, 50], [900, 50], [900, -50]],
            ]}))
            mask = replay.CorridorMask(replay.geojson_corridors(path))
            self.assertEqual(mask.intervals((0, 0), (2000, 0)), [(0, 0.45), (0.55, 1)])
            bands = replay.passage_bands({"mapElementList": [
                {"shapeType": "MapCross", "points": [0, 0, 2000, 0], "lineWidth": 200},
                {"shapeType": "MapCross", "points": [0, 0, 2000, 0], "lineWidth": 0},
            ]})
            self.assertEqual(len(bands), 1)
            self.assertTrue(bands[0].contains(1000, 99))
            self.assertFalse(bands[0].contains(1000, 101))

    def test_private_map_supports_wrapped_service_shape(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "map.json"
            obj = {"units": [{"id": "a", "category": "walkway", "polygon": ["0", "0", "400", "0", "400", "110", "0", "110"]}]}
            path.write_text(json.dumps(json.dumps({"success": True, "data": json.dumps(obj)})))
            self.assertEqual(replay.map_root(path), obj)
            self.assertTrue(replay.labeled_corridors(replay.map_root(path))[0].contains(200, 50))

    def test_turn_and_separated_corridor_strata_are_observable(self):
        ref = replay.Reference([(0, 100, 50), (100, 300, 50), (200, 300, 250), (300, 300, 450)])
        case = trial(ref, "tracking")
        with TemporaryDirectory() as directory:
            path = Path(directory) / "map.json"
            path.write_text(json.dumps({"units": [
                {"id": "a", "category": "walkway", "polygon": [0, 0, 400, 0, 400, 110, 0, 110]},
                {"id": "bend", "category": "walkway", "polygon": [250, 50, 350, 50, 350, 500, 250, 500]},
                {"id": "b", "category": "corridor", "polygon": [0, -110, 400, -110, 400, -10, 0, -10]},
            ]}))
            geometry = replay.TrackingGeometry(path, [case.session])
            self.assertEqual([unit.id for unit in geometry.adjacent["a"]], ["b"])
            plans = tuple(replay.tracking_plan(case, geometry))
            metrics = replay.tracking_scores(plans, case, [replay.Update(0, (100, -50))])
            self.assertTrue(metrics["turn"])
            self.assertTrue(any(crossed for _, crossed in metrics["adjacent_corridor"]))

    def test_tracking_gate_checks_coverage_and_error(self):
        before = replay.tracking_metrics([(0.3, False)] * 10)
        after = replay.tracking_metrics([(3.0, True)] * 8 + [(None, False)] * 2)
        self.assertEqual(replay.tracking_gate(before, after, 10)["status"], "regression")
        self.assertEqual(replay.tracking_gate(before, before, 10)["status"], "within_tolerance")
        self.assertEqual(replay.tracking_gate(before, before, 0)["status"], "unresolved")

    def test_end_to_end_prepared_split_exports_safe_paired_scores(self):
        # --jobs 3 replays modes, arms and cohorts concurrently; the report must not change.
        self.addCleanup(setattr, replay, "JOBS", replay.JOBS)
        self.addCleanup(setattr, replay, "EVAL_SLOTS", replay.EVAL_SLOTS)
        payloads = {}
        for jobs in (1, 3):
            with TemporaryDirectory() as directory:
                root = Path(directory)
                base = root / "public" / "ilc-imu"
                build, heldout = base / "build" / "build-name", base / "test" / "heldout-name"
                build.mkdir(parents=True)
                heldout.mkdir(parents=True)
                (base / "manifest.json").write_text(json.dumps({"build": [build.name], "test": [heldout.name], "drift": "imu"}))
                (base / "map.json").write_text("{}")
                (heldout / "imu.csv").write_text("t_ms,value\n" + "".join(f"{t},1\n" for t in range(0, 40100, 100)))
                (heldout / "truth.csv").write_text("t_ms,x_cm,y_cm\n" + "".join(f"{t},{t / 10},0\n" for t in range(0, 40100, 100)))
                for sensitive in ("anchors.csv", "pedometer.csv", "ble.csv", "log.txt", "meta.json"):
                    (heldout / sensitive).write_text('{"personal":"heldout-name","format_version":4}')
                binary, output = root / "eval", root / "report.json"
                binary.touch()
                invocations = []

                def fake_eval(args, command):
                    options = dict(zip(command, command[1:]))
                    self.assertEqual(options["--build"], str(build))
                    self.assertIn("--sequence-retrieval-diagnostics", command)
                    warmed = "--recovery-warm-start" in command
                    invocations.append((options["--cold-sequence"], "--blind-track" in command, warmed))
                    field = {"cellCm": 100, "cols": 40, "rows": 1, "cells": [[1, 1, 1]] * 40, "sigma": [[1, 1, 1]] * 40}
                    Path(options["--field-out"]).write_text(json.dumps(field))
                    with Path(options["--track-out"]).open("w", newline="") as stream:
                        writer = csv.writer(stream)
                        writer.writerow(("session", "run", "t_ms", "est_x", "est_y", "published", "forced_reset"))
                        for window in sorted(Path(options["--test"]).iterdir()):
                            self.assertNotIn("heldout-name", window.name)
                            self.assertFalse((window / "anchors.csv").exists())
                            self.assertFalse((window / "pedometer.csv").exists())
                            self.assertNotIn("heldout-name", (window / "meta.json").read_text())
                            self.assertEqual((window / "truth.csv").exists(), "--oracle-start" in command)
                            self.assertEqual(len((window / "arkit_pose.csv").read_text().splitlines()), 1)
                            warm_start = window / "warm_start.csv"
                            self.assertEqual(warm_start.is_file(), warmed)
                            x0, y0 = (0, 0)
                            if warmed:
                                with warm_start.open(newline="") as src:
                                    rows = list(csv.reader(src))
                                self.assertEqual(rows[0], ["x_cm", "y_cm"])
                                self.assertEqual(len(rows), 2)
                                x0, y0 = map(float, rows[1])
                            first = 56500 if warmed else (48000 if "--reset-at-ms" in command else 60000)
                            for t in range(first, 91000, 100):
                                reset = t == 60000 and "--reset-at-ms" in command
                                x = x0 + (t - first) / 10 if warmed else 0
                                writer.writerow((window.name, 1, t, x, y0, int(not reset), int(reset)))

                args = ["--work", str(root), "--eval", str(binary), "--out", str(output), "--seeds", "1",
                        "--max-starts-per-session", "1", "--fail-on-regression",
                        "--baseline-sequence", "4", "--candidate-sequence", "5", "--sequence-retrieval-diagnostics", "--jobs", str(jobs)]
                with patch.object(replay, "evaluator", side_effect=fake_eval):
                    self.assertEqual(replay.main(args), 0)
                payload = output.read_text()
                self.assertNotIn("heldout-name", payload)
                self.assertNotIn("build-name", payload)
                expected = [("4", True, False), ("5", True, False)] * 2 + \
                    [("4", True, True), ("5", True, True), ("4", False, False), ("5", False, False)]
                self.assertEqual(invocations if jobs == 1 else sorted(invocations),
                                 expected if jobs == 1 else sorted(expected))
                payloads[jobs] = json.loads(payload)
                report = json.loads(payload)["cohorts"][0]
                self.assertEqual(report["cold"]["existing"]["eligible10"], 1)
                self.assertEqual(report["reacquisition"]["matched_pre_loss_active_attempts"], 1)
                self.assertEqual(report["recovery_controlled"]["matched_pre_loss_correct_attempts"], 1)
                self.assertEqual(report["recovery_controlled"]["candidate"]["first_reacquired_within3m"], 1)
                self.assertEqual(report["tracking"]["all"]["status"], "within_tolerance")
        self.assertEqual(payloads[1], payloads[3])


if __name__ == "__main__":
    unittest.main()
