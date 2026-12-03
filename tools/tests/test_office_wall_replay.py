"""Exercise the CI adapter without Swift, credentials or a real dataset."""
from contextlib import redirect_stdout
import io
import json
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
    def test_cropped_entry_control_rebases_sensors_and_keeps_only_allowed_files(self):
        polygon = [(0, -100), (500, -100), (500, 100), (0, 100)]
        ref = [(t, (-50 if t < 12000 else 50, 0)) for t in range(5500, 15501, 250)]
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            session = root / "private-session"
            session.mkdir()
            (session / "imu.csv").write_text(
                "t_ms,raw\n" + "".join(f"{t},1\n" for t in range(5500, 15501, 250)))
            (session / "mag_raw.csv").write_text("t_ms,x,y,z\n5750,1,2,3\n6250,4,5,6\n")
            (session / "meta.json").write_text('{"format_version":4,"private":"do-not-copy"}')
            for name in ("review.csv", "anchors.csv", "ui.csv", "arkit_pose.csv"):
                (session / name).write_text("private-content")
            count, windows = replay.prepare_entry_control(session, ref, polygon, root / "crops")
            self.assertEqual(count, 1)
            self.assertEqual(windows, {"trial-1": (12000, 54000)})
            crop = root / "crops" / "trial-1"
            self.assertEqual({p.name for p in crop.iterdir()},
                             {"imu.csv", "mag_raw.csv", "meta.json", "arkit_pose.csv", "truth.csv"})
            self.assertEqual((crop / "imu.csv").read_text().splitlines()[1::36], ["60000,1", "69000,1"])
            self.assertEqual((crop / "mag_raw.csv").read_text(), "t_ms,x,y,z\n60250,4,5,6\n")
            truth = (crop / "truth.csv").read_text().splitlines()[1:]
            self.assertEqual(truth[0], "60000,-50,0")
            timestamps = [int(r.split(",")[0]) for r in truth]
            self.assertEqual(timestamps[-1], 69000)
            self.assertLessEqual(max(b - a for a, b in zip(timestamps, timestamps[1:])), 200)
            self.assertNotIn("private", (crop / "meta.json").read_text())
            self.assertEqual(len((crop / "arkit_pose.csv").read_text().splitlines()), 1)
            gapped = [(t, p) for t, p in ref if not 7250 <= t <= 7750]
            self.assertEqual(replay.prepare_entry_control(session, gapped, polygon, root / "gapped"), (1, {}))

    def test_seeded_control_scopes_to_its_own_entry_and_never_uses_track_truth(self):
        polygon = [(0, -100), (500, -100), (500, 100), (0, 100)]
        ref = [(t, (-50 if t < 12000 else 50, 0)) for t in range(11000, 15001, 250)]
        windows = {"trial-1": (12000, 54000)}
        with tempfile.TemporaryDirectory() as temp:
            track = Path(temp) / "track.csv"
            track.write_text("session,run,t_ms,published,est_x,est_y,ref_x,ref_y\n"
                             "trial-1,1,65750,1,-50,0,9999,9999\n"
                             "trial-1,1,66000,1,50,0,9999,9999\n")
            stats = replay.score_entry_control(track, windows, ref, polygon, 3, seeded=True)
            self.assertEqual(stats, {"matched": 1, "observed": 1, "eligible": 3, "output_tracks": 1,
                                     "recent_aligned": 1, "recent_within_2m": 1,
                                     "crossing_outcomes": {"matched": 1, "no_output_track": 2}})
            with self.assertRaisesRegex(replay.ReplayError, "Unexpected reference"):
                replay.score_entry_control(track, windows, ref, polygon, 3, seeded=False)
            track.write_text(track.read_text().replace(",9999,9999", ",,").replace("66000,1", "66000,0"))
            stats = replay.score_entry_control(track, windows, ref, polygon, 3, seeded=False)
            self.assertEqual(stats["matched"], 0)
            self.assertEqual(stats["observed"], 0)

    def test_seeded_and_unseeded_control_cli_share_fixtures_and_imu_flags(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            calls = []
            def fake_swift(command, **kwargs):
                calls.append(command)
                Path(command[command.index("--track-out") + 1]).write_text(
                    "session,run,t_ms,published,est_x,est_y,ref_x,ref_y\n")
                return subprocess.CompletedProcess(command, 0)
            with patch.object(replay.subprocess, "run", side_effect=fake_swift):
                result = replay.run_entry_control("swift", root, [], root, "candidate", root / "map",
                                                  [root / "survey"], root / "fixtures", {"trial-1": (1, 10)},
                                                  [], [(0, 0), (1, 0), (0, 1)], 3, {})
            self.assertEqual(result["unseeded"], result["known-start"])
            self.assertEqual(result["unseeded"]["unavailable"], "no evaluator tracks")
            self.assertEqual(result["unseeded"]["eligible"], 3)
            self.assertEqual(calls[0][:-1][:calls[0].index("--track-out")],
                             calls[1][:calls[1].index("--track-out")])
            self.assertEqual(calls[0][-1:], ["--no-reference"])
            self.assertEqual(calls[1][-4:], ["--oracle-start", "--start-heading", "unknown",
                                              "--no-tracking-calibration"])
            for command in calls:
                self.assertEqual(command[command.index("--motion") + 1], "pdr-imu")
                self.assertNotIn("--recovery-warm-start", command)
                self.assertNotIn("--reset-at-ms", command)

    def test_known_start_cadence_explains_gap_without_changing_acceptance(self):
        poly = [(0, -100), (500, -100), (500, 100), (0, 100)]
        ref = [(t, (-50 if t < 12000 else 50, 0)) for t in range(11000, 15001, 250)]
        windows = {"trial-1": (12000, 54000)}
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            track, cadence = root / "track.csv", root / "cadence.csv"
            track.write_text("session,run,t_ms,published,est_x,est_y,ref_x,ref_y,converged\n"
                             "trial-1,1,65750,1,-50,0,-50,0,1\n"
                             "trial-1,1,65800,0,20,0,-50,0,0\n"
                             "trial-1,1,66400,1,50,0,50,0,1\n")
            header = ",".join(replay.CADENCE_FIELDS) + "\n"
            endpoints = "trial-1,1,65750,1,1,1\ntrial-1,1,66400,1,1,1\n"
            cadence.write_text(header + endpoints
                               + "trial-1,1,65800,0,1,1\n"
                               + "trial-1,1,65900,1,0,1\n"
                               + "trial-1,1,66000,0,0,0\n"
                               # Strict interval: state at a timestamp outside the crossing pair is ignored.
                               + "trial-1,1,66700,0,1,1\n")
            expected = replay.score_entry_control(track, windows, ref, poly, 1, seeded=True)
            actual = replay.score_entry_control(track, windows, ref, poly, 1, seeded=True,
                                                cadence=cadence, fixtures=root)
            detail = actual.pop("cadence")
            self.assertEqual(actual, expected)
            self.assertEqual(actual["crossing_outcomes"], {"reporting_gap": 1})
            self.assertEqual(detail, {
                "reporting_gaps": 1, "diagnosed_gaps": 1, "gap_kinds": {"intermediate_fusion_ticks": 1},
                "interior_ticks": {"unpublished_estimate": 1, "published_but_reference_gated": 1,
                                   "also_missing_reference": 1, "no_estimate": 1},
                "unpublished_convergence": {"unconverged": 1},
            })
            original = track.read_text()
            for flags, outcome in [
                ("65800,0,20,0,-50,0,1", "room_only"),
                ("65800,0,20,0,-50,0,?", "convergence_state_unknown"),
                ("65800,0,nan,0,-50,0,1", "convergence_state_unknown"),
                ("65800,0,,0,-50,0,1", "convergence_state_unknown"),
            ]:
                with self.subTest(outcome=outcome, flags=flags):
                    track.write_text(original.replace("65800,0,20,0,-50,0,0", flags))
                    mutated = replay.score_entry_control(track, windows, ref, poly, 1, seeded=True,
                                                         cadence=cadence, fixtures=root)
                    changed = mutated.pop("cadence")
                    self.assertEqual(mutated, expected)
                    self.assertEqual(changed["interior_ticks"], detail["interior_ticks"])
                    self.assertEqual(changed["unpublished_convergence"], {outcome: 1})
            original_cadence = cadence.read_text()
            cadence.write_text(original_cadence.replace("65800,0,1,1", "65800,0,0,1"))
            track.write_text(original.replace("trial-1,1,65800,0,20,0,-50,0,0\n", ""))
            unreferenced = replay.score_entry_control(track, windows, ref, poly, 1, seeded=True,
                                                      cadence=cadence, fixtures=root)
            self.assertEqual(unreferenced["cadence"]["unpublished_convergence"],
                             {"convergence_state_unknown": 1})
            self.assertEqual(unreferenced["cadence"]["interior_ticks"]["unpublished_estimate"], 1)
            track.write_text(original)
            cadence.write_text(header + endpoints)
            # Ordinary track retained an intermediate unpublished row, so the absent cadence tick
            # cannot be mislabeled as no fusion.
            detail = replay.score_entry_control(track, windows, ref, poly, 1, seeded=True,
                                                cadence=cadence, fixtures=root)["cadence"]
            self.assertEqual(detail["gap_kinds"], {"track_cadence_disagree": 1})
            self.assertEqual(detail["diagnosed_gaps"], 0)
            cadence.write_text(header + endpoints.splitlines()[0] + "\n")
            detail = replay.score_entry_control(track, windows, ref, poly, 1, seeded=True,
                                                cadence=cadence, fixtures=root)["cadence"]
            self.assertEqual(detail["gap_kinds"], {"missing_or_ambiguous_endpoints": 1})
            cadence.unlink()
            detail = replay.score_entry_control(track, windows, ref, poly, 1, seeded=True,
                                                cadence=cadence, fixtures=root)["cadence"]
            self.assertEqual(detail["unavailable"], "no cadence CSV")
            self.assertEqual(detail["reporting_gaps"], 1)

    def test_room_only_posterior_uses_same_joined_gap_and_keeps_proxy_separate(self):
        poly = [(0, -100), (500, -100), (500, 100), (0, 100)]
        ref = [(t, (-50 if t < 12000 else 50, 0)) for t in range(11000, 15001, 250)]
        name = "fixture-private-name"
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            track, cadence = root / "track.csv", root / "cadence.csv"
            track_rows = [
                "65750,1,-50,0,-50,0,1",
                "65900,0,-50,0,-50,0,1",
                "66000,0,50,0,50,0,1",
                "66050,0,450,0,50,0,1",
                "66100,0,50,0,50,0,1",
                "66150,0,50,0,50,0,0",
                "66400,1,50,0,50,0,1",
                "66600,0,450,0,50,0,1",
            ]
            tick_rows = [
                "65750,1,1,1,,,",
                "65900,0,1,1,0.45,0.30,0,1",
                "66000,0,1,1,0.59,0.26,1,0",
                "66050,0,1,1,0.60,0.30,1,",
                "66100,0,1,1,0.60,0.48,1,0",
                "66150,0,1,1,0.60,0.35,1,0",
                "66400,1,1,1,,,,",
                "66600,0,1,1,0.60,0.35,1,0",
            ]
            # Blank optional fields used on the endpoints.
            tick_rows[0] += ","
            track.write_text("session,run,t_ms,published,est_x,est_y,ref_x,ref_y,converged\n"
                             + "".join(f"{name},1,{row}\n" for row in track_rows))
            header = replay.CADENCE_FIELDS + replay.CADENCE_ROOM_FIELDS + replay.CADENCE_SEAM_FIELDS
            cadence.write_text(",".join(header) + "\n" + "".join(f"{name},1,{row}\n" for row in tick_rows))
            windows = {name: (12000, 54000)}
            plain = replay.score_entry_control(track, windows, ref, poly, 1, seeded=True)
            result = replay.score_entry_control(track, windows, ref, poly, 1, seeded=True, cadence=cadence)
            cadence_counts = result.pop("cadence")
            proxy = result.pop("converged_dot_proxy")
            self.assertEqual(result, plain)
            self.assertEqual(result["crossing_outcomes"], {"reporting_gap": 1})
            self.assertEqual(proxy, {"eligible": 1, "matched": 1, "observed": 1,
                                     "crossing_outcomes": {"matched": 1}})
            self.assertEqual(cadence_counts["unpublished_convergence"], {"room_only": 4, "unconverged": 1})
            self.assertEqual(cadence_counts["room_only_posterior"], {
                "room_only_ticks": 4, "pair_present": 3, "pair_unavailable": 1, "invalid_room_fields": 1,
                "pair_mass_ge_85pct": 2, "pair_mass_below_85pct": 1,
                "shared_door_near": 2, "shared_door_not_near": 1, "shared_door_unknown": 1,
                "shared_open_seam": 1, "no_shared_open_seam": 1, "shared_open_seam_unknown": 2,
                "pair_mass_and_near_door": 2, "visual_aligned": 4, "visual_within_2m": 3,
                "pair_mass_and_near_door_visual_aligned": 2, "pair_mass_and_near_door_visual_within_2m": 1,
            })
            report = repr(cadence_counts) + repr(proxy)
            for private in (name, "66000", "12000"):
                self.assertNotIn(private, report)

    def test_room_cadence_preserves_legacy_and_validates_optional_columns(self):
        def parse(top, second, door, seam=""):
            return replay.cadence_room_state(dict(zip(replay.CADENCE_ROOM_FIELDS + replay.CADENCE_SEAM_FIELDS,
                                                      (top, second, door, seam))))
        self.assertEqual(parse("0.52", "", ""), (0.52, None, None, None))
        self.assertEqual(parse("", "", ""), (None, None, None, None))
        self.assertEqual(parse("0.52", "0.3", "0", "1"), (0.52, 0.3, False, True))
        for args in (("nan", "0.3", "1"), ("0.2", "0.3", ""), ("0.9", "0.2", ""),
                     ("0.5", "", "1"), ("0.5", "0.2", "x"), ("0.9", "0.1", "", "x")):
            self.assertIsNone(parse(*args))
        with tempfile.TemporaryDirectory() as temp:
            cadence = Path(temp) / "cadence.csv"
            row = "trial-1,1,60000,1,1,1"
            windows = {"trial-1": (1, 60000)}
            cadence.write_text(",".join(replay.CADENCE_FIELDS) + "\n" + row + "\n")
            legacy, posterior = replay.load_entry_cadence(cadence, windows, 1)
            self.assertIsNone(posterior)
            cadence.write_text(",".join(replay.CADENCE_FIELDS + replay.CADENCE_ROOM_FIELDS)
                               + "\n" + row + ",0.5,0.2,0\n")
            modern, posterior = replay.load_entry_cadence(cadence, windows, 1)
            self.assertEqual(modern, legacy)
            self.assertEqual(posterior, {("trial-1", 1): {0: (0.5, 0.2, False, None)}})

    def test_cadence_counts_no_fusion_with_or_without_input_and_nonforward_time(self):
        name = "trial-1"
        windows = {name: (12000, 54000)}
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            cadence = root / "cadence.csv"
            fixture = root / name
            fixture.mkdir()
            imu = fixture / "imu.csv"
            header = ",".join(replay.CADENCE_FIELDS) + "\n"
            cadence.write_text(header + "".join(
                f"{name},{run},{stamp},1,1,1\n" for run in range(1, 5) for stamp in (65750, 66400)))
            ordered = {(name, 1): (11750, 12400), (name, 2): (11750, 11750), (name, 3): (12400, 11750)}
            flags = {key: {} for key in ordered}
            imu.write_text("t_ms,other\n65750,0\n65900,0\n66400,0\n")
            res = replay.entry_cadence_summary(cadence, root, windows, 4, ordered, flags)
            self.assertEqual(res["gap_kinds"], {"no_fusion_ticks_despite_imu_csv_rows": 1,
                                                "duplicate_report_time": 1, "non_forward_report_time": 1})
            imu.write_text("t_ms,other\n65750,0\n66400,0\n")
            self.assertEqual(replay.entry_cadence_summary(cadence, root, windows, 4, ordered, flags)
                             ["gap_kinds"]["no_intermediate_imu_csv_rows"], 1)
            self.assertEqual(replay.entry_cadence_summary(cadence, None, windows, 4, ordered, flags)
                             ["gap_kinds"]["no_fusion_ticks_imu_unknown"], 1)
            imu.unlink()
            self.assertEqual(replay.entry_cadence_summary(cadence, root, windows, 4, ordered, flags)
                             ["gap_kinds"]["no_fusion_ticks_imu_unknown"], 1)
            cadence.write_text(header + f"{name},1,65750,1,1,0\n")
            self.assertEqual(replay.entry_cadence_summary(cadence, root, windows, 4, ordered, flags)
                             ["unavailable"], "invalid cadence CSV")

    def test_entry_control_cadence_opt_in_only_for_candidate_and_falls_back(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            calls = []
            def fake_swift(command, **kwargs):
                calls.append(command)
                if "--cadence-out" in command:
                    return subprocess.CompletedProcess(command, 2)
                Path(command[command.index("--track-out") + 1]).write_text(
                    "session,run,t_ms,published,est_x,est_y,ref_x,ref_y\n")
                return subprocess.CompletedProcess(command, 0)
            with patch.object(replay.subprocess, "run", side_effect=fake_swift):
                for variant in ("baseline", "candidate"):
                    outcome = replay.run_entry_control(
                        "swift", root, [], root, variant, root / "map", [root / "survey"], root / "fixtures",
                        {"trial-1": (1, 10)}, [], [(0, 0), (1, 0), (0, 1)], 3, {}, cadence_diagnostics=True)
                    self.assertNotIn("cadence", outcome["unseeded"])
                    if variant == "baseline":
                        self.assertNotIn("cadence", outcome["known-start"])
                    else:
                        self.assertEqual(outcome["known-start"]["cadence"]["unavailable"], "no cadence CSV")
            self.assertEqual(len(calls), 5)
            self.assertEqual(calls[3][-2], "--cadence-out")
            self.assertEqual(calls[3][:-2], calls[4])
            self.assertIn("--oracle-start", calls[3])
            self.assertTrue(all("--cadence-out" not in calls[i] for i in (0, 1, 2, 4)))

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

    def test_visual_scoring_uses_map_truth_and_refuses_to_bridge_gaps(self):
        with tempfile.TemporaryDirectory() as td:
            session = Path(td)
            (session / "review.csv").write_text(
                "t_ms,truth_x_cm,truth_y_cm,est_x_cm,est_y_cm\n"
                "1000,0,0,99,99\n1200,100,0,99,99\n2200,200,0,99,99\n"
                "2300,nan,0,99,99\n", encoding="utf-8")
            reference = replay.visual_reference(session)
        rows = [((0, 0), (20, 0), 1000, ""), ((0, 0), (150, 0), 1100, ""),
                ((0, 0), (0, 0), 1600, ""), ((0, 0), None, 2200, "")]
        stats = replay.visual_stats({("a", 1): rows, ("b", 1): rows}, {"a": reference})
        self.assertEqual((stats["scored"], stats["eligible"], stats["sessions"]), (2, 3, 1))
        self.assertAlmostEqual(stats["median_m"], 0.6)
        self.assertEqual(stats["p90_m"], 1.0)

    def test_paired_door_requires_reproduced_and_observable_movement(self):
        name = ("synthetic-door", 1)
        ref = [(1000 + i * 200, (i * 60, 0)) for i in range(4)]
        def track(positions):
            return [((i * 60, 0), p, stamp, "") for i, ((stamp, _), p) in enumerate(zip(ref, positions))]
        old = {name: track([(0, 0)] * 4)}
        good = {name: track([p for _, p in ref])}
        missing = {name: track([(0, 0), None, None, (180, 0)])}
        jump = {name: track([(0, 0), (400, 0), (130, 0), (180, 0)])}
        self.assertEqual(replay.paired_door_regression(old, good, ref),
                         {"reproduced": 1, "cleared": 1, "unresolved": 0, "unobserved": 0})
        self.assertEqual(replay.paired_door_regression(old, missing, ref)["unobserved"], 1)
        self.assertEqual(replay.paired_door_regression(old, jump, ref)["unresolved"], 1)
        self.assertEqual(replay.paired_door_regression(good, good, ref)["reproduced"], 0)

    def test_visual_room_entry_does_not_accept_a_frozen_dot_or_jump(self):
        poly = [(0, 0), (400, 0), (400, 400), (0, 400)]
        ref = [(1000 + 200*i, (x, 50)) for i, x in enumerate([-80, -60, -40, 40, 60, 80])]
        def track(positions):
            return {("synthetic-door", 1): [
                ((0, 0), point, t, "") for (t, _), point in zip(ref, positions)]}
        old = track([(-40, 50)] * len(ref))
        good = track([point for _, point in ref])
        jump = track([(-400, 50)] * 3 + [(40, 50), (60, 50), (80, 50)])
        missing = track([None] * 3 + [(40, 50), (60, 50), (80, 50)])
        too_early = track([(-80, 50), (40, 50), (50, 50), (40, 50), (60, 50), (80, 50)])
        self.assertIsNone(replay.labeled_entry_regression(old, good, ref, None))
        score = replay.labeled_entry_regression(old, good, ref, poly)
        self.assertEqual(score["entries"], 1)
        self.assertEqual([score[k]["matched"] for k in ("baseline", "candidate")], [0, 1])
        self.assertEqual(score["candidate"]["approach"], {
            "scored": 1, "median_m": 0.0, "within_1_5m": 1, "over_3_5m": 0,
            "ever_within_2m": 1, "prior_observed": 1})
        bad_approach = replay.labeled_entry_regression(old, jump, ref, poly)["candidate"]["approach"]
        self.assertEqual(bad_approach["median_m"], 3.6)
        self.assertEqual(bad_approach["over_3_5m"], 1)
        self.assertEqual(bad_approach["ever_within_2m"], 0)
        self.assertEqual(replay.labeled_entry_regression(old, jump, ref, poly)["candidate"]["matched"], 0)
        self.assertEqual(replay.labeled_entry_regression(old, too_early, ref, poly)["candidate"]["matched"], 0)
        self.assertEqual(replay.labeled_entry_regression(old, missing, ref, poly)["candidate"]["observed"], 0)

    def test_strict_entry_scoring_keeps_first_crossing_and_partitions_outcomes(self):
        poly = [(0, 0), (500, 0), (500, 500), (0, 500)]
        entry = 2000
        before, inside, too_far = (-20, 50), (30, 50), (250, 50)
        ref = [(t, before if t < entry else inside) for t in range(1000, 8251, 250)]
        def score(reports, truth=ref, *, lookahead=False):
            rows = [(None, p, t, "") for t, p in reports]
            return replay.strict_room_crossing(rows, truth, [t for t, _ in truth], poly, entry, lookahead)
        endpoints = [(1750, before), (2000, inside), (2250, inside)]
        self.assertEqual(score(endpoints), (True, "matched"))
        # Exactly 500 ms, 300 cm movement and 200 cm error are allowed;
        # the deadline is inclusive.
        self.assertEqual(score([(1750, before), (4500, (-70, 50)), (5000, (230, 50))]),
                         (True, "matched"))
        self.assertEqual(score([(2000, inside)]), (False, "no_pre_entry_report"))
        self.assertEqual(score([(1750, inside), *endpoints[1:]]), (True, "first_report_already_inside"))
        self.assertEqual(score([(1750, before), (1999, inside), *endpoints[1:]]),
                         (True, "before_visual_entry"))
        self.assertEqual(score([(1499, (-500, 50)), *endpoints[1:]]), (True, "reporting_gap"))
        self.assertEqual(score([(1750, (-500, 50)), *endpoints[1:]]), (True, "jump_over_3m"))
        self.assertEqual(score(endpoints, [(1000, before), (1750, before), (2251, inside)]),
                         (False, "truth_gap"))
        self.assertEqual(score(endpoints, [(1750, before), (2000, before), (2250, inside)]),
                         (True, "truth_outside_room"))
        self.assertEqual(score([(1750, before), (2000, too_far), (2250, inside)]),
                         (True, "error_over_2m"))
        self.assertEqual(score([(1750, before), (2250, before)], ref[:4]),
                         (False, "no_aligned_post_entry_report"))
        self.assertEqual(score([(1750, before), (2000, before)]), (True, "no_crossing_sparse_reports"))
        outside = [(t, before) for t in range(1750, 5001, 250)]
        self.assertEqual(score(outside), (True, "no_crossing_continuously_outside"))
        late = [*outside, (5250, inside), (5500, inside)]
        self.assertEqual(score(late, lookahead=True), (True, "late_aligned_crossing"))
        self.assertEqual(score(late), (True, "no_crossing_continuously_outside"))
        cover = [(t, p) for t, p in ref if not 3000 <= t <= 4000]
        self.assertEqual(score(late, cover, lookahead=True), (True, "no_crossing_continuously_outside"))
        false_entry = [(t, before if t == 5250 else p) for t, p in ref]
        self.assertEqual(score(late, false_entry, lookahead=True), (True, "no_crossing_continuously_outside"))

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
        self.assertIsNone(stats["median_heading_spread_deg"])
        self.assertIsNone(stats["wall_hits"])
        self.assertIsNone(stats["coast_time_share"])
        self.assertIsNone(stats["longest_coast_m"])
        self.assertIsNone(stats["stall_classes"])

    def test_coast_aggregates_use_elapsed_time_and_break_at_tracking_or_run_boundary(self):
        with tempfile.TemporaryDirectory() as td:
            track = Path(td) / "odo.csv"
            header = "session,run,t_ms,ref_x,ref_y,odo_x,odo_y,est_x,est_y,converged,coasting\n"
            track.write_text(
                header + "a,1,1000,,,0,0,0,0,1,0\n"
                "a,1,1250,,,30,0,30,0,1,1\n"
                "a,1,1500,,,60,0,60,0,1,1\n"
                "a,1,2000,,,60,40,60,40,1,0\n"
                "a,1,2500,,,90,40,90,40,1,1\n"
                "a,2,1000,,,0,0,0,0,1,1\n"
                "a,2,1250,,,45,0,45,0,1,0\n", encoding="utf-8")
            stats = replay.aggregate(track, {("a", 1), ("a", 2)})
            track.write_text(header + "a,1,1000,,,0,0,0,0,1,0\n"
                             "a,1,1500,,,100,0,100,0,1,0\n", encoding="utf-8")
            no_coast = replay.aggregate(track, {("a", 1)})
        self.assertEqual(stats["coast_time_share"], 0.5714)
        self.assertEqual(stats["longest_coast_m"], 0.7)
        self.assertEqual(no_coast["coast_time_share"], 0)
        self.assertEqual(no_coast["longest_coast_m"], 0)

    def test_motion_aggregates_distinguish_no_predictions_and_zero_hits(self):
        with tempfile.TemporaryDirectory() as td:
            track = Path(td) / "odo.csv"
            header = ("session,run,t_ms,ref_x,ref_y,odo_x,odo_y,est_x,est_y,converged,"
                      "heading_spread_deg,wall_hits,wall_trials\n")
            idle = "a,1,1000,,,0,0,,,0,,,\n"
            track.write_text(header + idle, encoding="utf-8")
            unavailable = replay.aggregate(track, {("a", 1)})
            track.write_text(header + idle + "a,1,1250,,,30,0,,,0,85,0,10\n"
                             "a,1,1500,,,60,0,60,0,1,15,0,20\n", encoding="utf-8")
            stats = replay.aggregate(track, {("a", 1)})
        self.assertIsNone(unavailable["p90_heading_spread_deg"])
        self.assertIsNone(unavailable["wall_trials"])
        self.assertEqual(stats["median_heading_spread_deg"], 50)
        self.assertEqual(stats["p90_heading_spread_deg"], 85)
        self.assertEqual(stats["heading_spread_samples"], 2)
        self.assertEqual((stats["wall_hits"], stats["wall_trials"]), (0, 30))

    def test_stalls_count_long_plateaus_once_and_do_not_bridge_loss_or_time_gaps(self):
        def row(odo, shown, ms):
            return ((odo, 0), None if shown is None else (shown, 0), ms, "")

        rows = [row(0, 0, 0), row(60, 3, 500), row(120, 4, 900), row(240, 4, 1600),
                row(300, 35, 2000), row(355, 35, 2400), row(440, None, 2900), row(500, 35, 3300),
                row(600, 35, 6200), row(655, 35, 6500), row(710, 35, 6900)]
        self.assertEqual(replay.stall_count(rows), 2)
        self.assertIsNone(replay.stall_count([row(0, 0, None), row(200, 0, None)]))
        self.assertEqual(replay.stall_count([row(0, 0, 100), row(100, 30, 800)]), 0)

    def test_stall_classes_use_one_vote_per_full_plateau_and_keep_missing_separate(self):
        with tempfile.TemporaryDirectory() as td:
            track = Path(td) / "odo.csv"
            track.write_text(
                "session,run,t_ms,ref_x,ref_y,odo_x,odo_y,est_x,est_y,converged,coasting,wall_motion\n"
                "a,1,1000,,,0,0,0,0,1,0,\n"
                "a,1,1500,,,60,0,0,0,1,0,furniture:head_on:0:0:0\n"
                "a,1,2000,,,120,0,0,0,1,1,wall:grazing:1:0:1\n"
                "a,1,2500,,,180,0,0,0,1,1,wall:grazing:1:1:0\n"
                "a,1,3000,,,240,0,,,0,0,\n"
                "a,1,3500,,,300,0,100,0,1,1,\n"
                "a,1,4000,,,400,0,100,0,1,1,furniture:head_on:0:0:0\n"
                "a,2,1000,,,0,0,0,0,1,0,\n"
                "a,2,2000,,,100,0,0,0,1,0,\n", encoding="utf-8")
            stats = replay.aggregate(track, {("a", 1), ("a", 2)})
        self.assertEqual(stats["stall_count"], 3)
        self.assertEqual(stats["stall_classes"], [
            {"obstacle": "furniture", "approach": "head_on", "slide_attempted": "no", "lateral_attempted": "no",
             "below_global_retry_gate": "no", "coast": "coast", "count": 1},
            {"obstacle": "unavailable", "approach": "unavailable", "slide_attempted": "unavailable",
             "lateral_attempted": "unavailable", "below_global_retry_gate": "unavailable",
             "coast": "tracking", "count": 1},
            {"obstacle": "wall", "approach": "grazing", "slide_attempted": "yes", "lateral_attempted": "yes",
             "below_global_retry_gate": "yes", "coast": "mixed", "count": 1},
        ])

    def test_jump_reasons_use_the_landing_tick_and_separate_reporting_gaps(self):
        with tempfile.TemporaryDirectory() as td:
            track = Path(td) / "odo.csv"
            track.write_text(
                "session,run,t_ms,ref_x,ref_y,odo_x,odo_y,est_x,est_y,converged,jump_reason\n"
                "a,1,1000,,,0,0,900,0,1,reacquisition\n"  # First fix is not a jump.
                "a,1,1250,,,30,0,1200,0,1,coast_reanchor\n"  # Exactly 3 m, not counted.
                "a,1,1500,,,60,0,1550,0,1,cluster_switch\n"
                "a,1,1750,,,90,0,,,0,\n"
                "a,1,2000,,,120,0,1900,0,1,recovery_after_lost\n"
                "a,1,2250,,,150,0,2300,0,1,fixture-private-event\n"
                "a,1,2500,,,180,0,2700,0,1,\n", encoding="utf-8")
            stats = replay.aggregate(track, {("a", 1)})
        self.assertTrue(stats["jump_reasons_available"])
        self.assertEqual(stats["jumps_gt_3m"], 4)
        self.assertEqual(stats["jumps_after_reporting_gap"], 1)
        self.assertEqual(stats["jump_reasons"], {"cluster_switch": 1, "recovery_after_lost": 1, "unattributed": 2})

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
            self.assertEqual(list(extra_live), ["fixture-private-extra"])
            return (root / "map.json", [root / "fixture-survey"], [root / "fixture-private-live"],
                    [root / "fixture-private-extra"], "synthetic-map")

        def git(argv, **kwargs):
            self.assertTrue(replay.PRIVATE_ENV.isdisjoint(kwargs["env"]))
            self.assertEqual(kwargs["stderr"], subprocess.DEVNULL)
            if argv[1] == "rev-parse":
                self.assertEqual(argv[-1][-9:], "^{commit}")
                ref = argv[-1][:-9]
                return (head if ref == "HEAD" else ref) + "\n"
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
            if "--scratch-path" in argv:
                self.assertEqual(package, ROOT / "ios/HPASSKit")
                scratch = Path(argv[argv.index("--scratch-path") + 1])
                self.assertFalse(scratch.is_relative_to(ROOT))
                commit = head
            else:
                commit = (package / "Sources/hpass-eval/main.swift").read_text(encoding="utf-8")
            packages.append(commit)
            track = Path(argv[argv.index("--odo-out") + 1])
            session = Path(argv[argv.index("--test") + 1]).name
            has_reasons = commit == head
            distance = 400 if commit == base or session == "fixture-private-extra" else 100
            with track.open("w", encoding="utf-8") as out:
                out.write("session,run,t_ms,ref_x,ref_y,odo_x,odo_y,est_x,est_y,converged"
                          + (",jump_reason,heading_spread_deg,wall_hits,wall_trials,coasting\n" if has_reasons else "\n"))
                for run in range(1, 4):
                    out.write(f"{session},{run},1000,,,0,0,0,0,1" + (",,,,,1\n" if has_reasons else "\n"))
                    out.write(f"{session},{run},1500,,,100,0,{distance},0,1"
                              + (f",challenger_relocation,{10 * run},2,10,0\n" if has_reasons else "\n"))
            print("private Swift diagnostics", file=kwargs["stdout"])
            return subprocess.CompletedProcess(argv, 0)

        output = io.StringIO()
        worktree_output = io.StringIO()
        with tempfile.TemporaryDirectory() as td, \
             patch.dict(os.environ, {"HPASS_URL": "office.invalid", "HPASS_KEY": "fixture-secret"}), \
             patch.object(replay, "download_dev", side_effect=download), \
             patch.object(replay.shutil, "which", return_value="swift"), \
             patch.object(replay.subprocess, "check_output", side_effect=git), \
             patch.object(replay.subprocess, "run", side_effect=swift), redirect_stdout(output):
            extra = Path(td) / "extra.txt"
            extra.write_text("fixture-private-extra\n", encoding="utf-8")
            replay.main(["--baseline", base, "--candidate", head, "--runs", "3", "--format", "markdown",
                         "--extra-live", str(extra)])
            with redirect_stdout(worktree_output):
                replay.main(["--baseline", base, "--candidate-worktree", "--format", "markdown",
                             "--extra-live", str(extra)])
        self.assertEqual(archived, [base, head, base])
        self.assertEqual(packages, [base, base, head, head] * 2)
        self.assertIn("| Candidate (worktree @ `bbbbbbbbbbbb`) |", worktree_output.getvalue())
        report = output.getvalue()
        self.assertIn("| Baseline (`aaaaaaaaaaaa`) | 3 | 4.000× | 100.0% |", report)
        self.assertIn("| Candidate (`bbbbbbbbbbbb`) | 0 | 1.000× | 100.0% |", report)
        self.assertIn("| Baseline | unavailable (older evaluator): 3 | 0 |", report)
        self.assertIn("| Candidate | none | 0 |", report)
        self.assertIn("| Candidate | `challenger_relocation`: 3 | 0 |", report)
        self.assertIn("| Baseline | unavailable | unavailable |", report)
        self.assertIn("| Candidate | 20.0 / 30.0 (n=3) | 6 / 30 (20.0%) |", report)
        self.assertIn("| Candidate | 100.0% | 1.00 |", report)
        for private in ("fixture-private-live", "fixture-private-extra", "fixture-survey",
                        "fixture-secret", "private Swift diagnostics"):
            self.assertNotIn(private, report)


    def test_combined_diagnostics_keep_cadence_and_opt_into_multi_without_changing_pair(self):
        import office_cold_audit as audit

        def download(root, extra_live=()):
            fixture = root / "synthetic-door"
            fixture.mkdir()
            (fixture / "meta.json").write_text('{"map_id":"synthetic-map"}')
            return root / "map.json", [root / "survey"], [root / "dev"], [fixture], "synthetic-map"

        def run(argv, **kwargs):
            self.assertIn("--no-reference", argv)
            self.assertNotIn("--oracle-start", argv)
            self.assertNotIn("--sequence-audit-out", argv)
            return subprocess.CompletedProcess(argv, 0)

        output = io.StringIO()
        partial = io.StringIO()
        natural = {"runs": 3}
        control = {"known-start": {"cadence": {"diagnosed_gaps": 1}}}
        with patch.object(replay, "download_dev", side_effect=download), \
             patch.object(replay.shutil, "which", return_value="swift"), \
             patch.object(replay, "visual_reference", side_effect=lambda p: [(1000, (0, 0))]
                          if p.name == "synthetic-door" else []), \
             patch.object(replay, "door_entry_polygon", return_value=[(0, 0)]), \
             patch.object(replay, "labeled_entry_times", return_value=[1000]), \
             patch.object(replay, "labeled_entry_regression", return_value=None), \
             patch.object(replay, "prepare_entry_control", return_value=(1, {"trial-1": (1000, 0)})), \
             patch.object(replay, "run_entry_control", return_value=control) as control_call, \
             patch.object(replay, "source_tree", side_effect=lambda commit, repo, dst, env: dst), \
             patch.object(replay.subprocess, "check_output", return_value="a" * 40), \
             patch.object(replay.subprocess, "run", side_effect=run) as commands, \
             patch.object(replay, "aggregate", return_value={"pair_metric": 7}), \
             patch.object(audit, "natural_report", return_value=natural), \
             patch.object(audit, "sidecar_report", side_effect=[{"status": "multi_query",
                          "unavailable": "evaluator_unavailable"}, OSError()]) as sidecar, redirect_stdout(output):
            replay.main(["--entry-control", "--cold-audit"])
            with redirect_stdout(io.StringIO()):
                replay.main([])
            with tempfile.TemporaryDirectory() as temp, redirect_stdout(partial):
                requested = Path(temp) / "extra.txt"
                requested.write_text("synthetic-door\nsynthetic-denied\n")
                replay.main(["--entry-control", "--cold-audit", "--extra-live", str(requested)])
        self.assertEqual(sidecar.call_count, 2)
        self.assertEqual(control_call.call_count, 2)
        self.assertTrue(all(call.kwargs == {"cadence_diagnostics": True} for call in control_call.call_args_list))
        self.assertTrue(all(call.kwargs == {"multi_query": True} for call in sidecar.call_args_list))
        self.assertEqual(sum("--track-out" in call.args[0] for call in commands.call_args_list), 2)
        result = json.loads(output.getvalue())
        self.assertEqual(result["entry_control"]["variants"]["candidate"], control)
        self.assertIn("recorded_ui_entry", result)
        self.assertEqual(result["extra_baseline"], {"pair_metric": 7})
        self.assertEqual(result["extra_candidate"], {"pair_metric": 7})
        self.assertEqual(result["cold_audit"]["baseline"]["sidecar"]["unavailable"], "evaluator_unavailable")
        self.assertEqual(result["cold_audit"]["candidate"]["sidecar"]["status"], "invalid_diagnostic_output")


        incomplete = json.loads(partial.getvalue())
        self.assertEqual(incomplete["extra_live_unavailable"], 1)
        self.assertEqual(incomplete["door_regression_unavailable"], "extra cohort access incomplete")
        self.assertEqual(incomplete["entry_control"]["crops"], 0)
        self.assertEqual(incomplete["cold_audit"], {"baseline": None, "candidate": None})
        self.assertEqual(incomplete["baseline"], {"pair_metric": 7})
        self.assertEqual(incomplete["extra_baseline"], {"pair_metric": 7})
        self.assertNotIn("synthetic-door", partial.getvalue())
        self.assertNotIn("synthetic-denied", partial.getvalue())

    def test_select_door_fixture_requires_unique_authorized_map_aligned_transition(self):
        polygon = [(0, -100), (500, -100), (500, 100), (0, 100)]
        clean = [(t, (-50 if t < 1600 else 50, 0)) for t in range(1000, 2201, 200)]
        never = [(t, (-50, 0)) for t, _ in clean]
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            dev, extra, other_map, undiscovered, untagged = (root / name for name in
                    ("synthetic-dev", "synthetic-extra", "other-map", "not-in-input", "untagged"))
            for session in (extra, other_map, untagged):
                session.mkdir()
            (extra / "meta.json").write_text('{"map_id":"synthetic-map"}')
            (other_map / "meta.json").write_text('{"map_id":"different-map"}')
            (untagged / "meta.json").write_text('{"format_version":4}')
            reviews = {dev: never, extra: clean, other_map: clean, undiscovered: clean, untagged: clean}
            self.assertEqual(replay.select_door_fixture([dev], [other_map, extra, untagged], reviews,
                                                        polygon, "synthetic-map"), (extra, [1600], None))
            reviews[dev] = clean
            self.assertEqual(replay.select_door_fixture([dev], [extra], reviews, polygon, "synthetic-map"),
                             (None, (), "multiple authorized visual room fixtures"))
            reviews[dev] = never
            reviews[extra] = [r for r in clean if r[0] not in (1200, 1400)]
            self.assertEqual(replay.select_door_fixture([dev], [extra, other_map], reviews, polygon,
                                                        "synthetic-map"),
                             (None, (), "no authorized map-aligned visual room transition"))

    def test_denied_requested_extra_does_not_retry_or_erase_dev(self):
        sample = "mag_20000101_000000_files"
        observed = []

        def zips(survey):
            content = io.BytesIO()
            with zipfile.ZipFile(content, "w") as archive:
                archive.writestr("imu.csv", "t_ms\n")
                if survey:
                    archive.writestr("arkit_pose.csv", "t_ms\n")
                    archive.writestr("anchors.csv", "t_ms\n")
            return content.getvalue()

        dataset = {"id": "office-v1", "map": {"map_id": "synthetic-map"},
                   "sets": {"dev": [
                       {"map_id": "synthetic-map", "kind": "survey", "name": "survey",
                        "file": "survey.zip", "reference": "survey_anchor_registered"},
                       {"map_id": "synthetic-map", "kind": "live", "name": "live",
                        "file": "live.zip", "reference": "none"},
                   ]}}
        fixtures = {"/api/datasets": json.dumps(dataset).encode(), "/api/maps/synthetic-map": b"{}",
                    "/api/sessions/survey.zip": zips(True), "/api/sessions/live.zip": zips(False)}

        def open_fixture(request, timeout):
            self.assertEqual(request.get_header("Authorization"), "Bearer fixture-token")
            path = replay.urllib.parse.urlsplit(request.full_url).path
            observed.append(path)
            if path == f"/api/sessions/{sample}.zip":
                raise HTTPError(request.full_url, 403, "forbidden", {}, None)
            result = io.BytesIO(fixtures[path])
            result.status = 200
            return result

        with tempfile.TemporaryDirectory() as temp, \
             patch.dict(os.environ, {"HPASS_URL": "office.invalid", "HPASS_KEY": "fixture-token"}), \
             patch("office_wall_replay.urllib.request.OpenerDirector.open", side_effect=open_fixture):
            _, survey, live, extra, map_id = replay.download_dev(Path(temp), [sample])
        self.assertEqual(([p.name for p in survey], [p.name for p in live], extra, map_id),
                         (["survey"], ["live"], [], "synthetic-map"))
        self.assertEqual(observed.count(f"/api/sessions/{sample}.zip"), 1)


if __name__ == "__main__":
    unittest.main()
