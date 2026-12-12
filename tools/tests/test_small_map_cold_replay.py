import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
import cold_start_replay as replay
import small_map_cold_replay as small


def scored(updates, *, seed=1, session="a", length_ms=21000):
    ref = replay.Reference([(0, 0, 0), (length_ms, length_ms / 10, 0)])
    route = replay.Session(session, "sim_small", Path("."), (ref,), 0, length_ms)
    trial = replay.Trial(f"{session}-0", route, ref, "cold", 0, length_ms)
    shifted = [replay.Update(t + trial.offset, p) for t, p in updates]
    return small.score(trial, seed, shifted, lambda _: True)


class SmallMapColdReplayTests(unittest.TestCase):
    def test_first_fix_is_not_first_correct_or_current_fix(self):
        row = scored([(5000, (1001, 0)), (10000, (900, 0))])
        self.assertFalse(row["first_fix_within1m_by10"])
        self.assertTrue(row["within1m_at10"])
        self.assertTrue(row["wrong20_given_publish"])
        self.assertFalse(row["wrong_at10_given_active"])
        early = scored([(1000, (100, 0)), (9900, None)])
        self.assertTrue(early["first_fix_within1m_by10"])
        self.assertFalse(early["active10"])
        self.assertFalse(early["nofix10"])
        self.assertIsNone(early["wrong_at10_given_active"])

    def test_thresholds_and_short_or_empty_windows(self):
        self.assertTrue(scored([(10000, (1100, 0))])["first_fix_within1m_by10"])
        self.assertFalse(scored([(10001, (1000, 0))])["first_fix_within1m_by10"])
        self.assertFalse(scored([(10000, (1500, 0))])["wrong_at10_given_active"])
        self.assertTrue(scored([(10000, (1501, 0))])["wrong_at10_given_active"])
        short = scored([], length_ms=9900)
        self.assertIsNone(short["first_fix_within1m_by10"])
        self.assertIsNone(short["wrong20"])
        empty = scored([])
        self.assertFalse(empty["first_fix_within1m_by10"])
        self.assertTrue(empty["nofix10"])
        self.assertFalse(empty["wrong20"])
        self.assertIsNone(empty["wrong20_given_publish"])

    def test_paired_session_support_excludes_unpublished_only_for_conditional_metric(self):
        old = [scored([(10000, (2000, 0))], seed=k, session=s) for s in "ab" for k in (1, 2)]
        new = [scored([(10000, (1000, 0))] if s == "a" else [], seed=k, session=s)
               for s in "ab" for k in (1, 2)]
        summary = small.summarize(old, new)
        self.assertEqual(summary["candidate"]["wrong20_given_publish"]["n"], 2)
        self.assertEqual(summary["baseline"]["wrong20_given_publish"]["n"], 4)
        pairs = summary["paired_session_bootstrap"]
        self.assertEqual(pairs["wrong20"]["sessions"], 2)
        self.assertEqual(pairs["wrong20"]["n"], 4)
        self.assertEqual(pairs["wrong20_given_publish"]["sessions"], 1)
        self.assertEqual(pairs["wrong20_given_publish"]["delta"], -1)
        self.assertIsNone(pairs["wrong20_given_publish"]["ci90"])
        self.assertEqual(pairs["first_fix_within1m_by10"]["delta"], 0.5)
        with self.assertRaises(ValueError):
            small.summarize(old, new[::-1])

    def test_sim_only_blind_inputs_identical_for_both_binaries(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp) / "sim"
            for purpose in ("build", "test"):
                d = root / purpose / f"sim_{purpose}_00"
                d.mkdir(parents=True)
                (d / "meta.json").write_text(json.dumps({"source": "sim_small", "purpose": purpose}))
            (d / "truth.csv").write_text("t_ms,x_cm,y_cm\n" + "".join(
                f"{t},{t / 10},0\n" for t in range(0, 25001, 500)))
            (d / "imu.csv").write_text("t_ms,ax\n0,1\n10000,1\n20000,1\n25000,1\n")
            (root / "map.json").write_text('{"floorName":"sim-pair"}')
            manifest = {"layout": "pair", "drift": "imu", "seed": 1,
                        "build": ["sim_build_00"], "test": ["sim_test_00"]}
            (root / "manifest.json").write_text(json.dumps(manifest))
            out = Path(tmp) / "report.json"
            binaries = [Path(tmp) / label for label in ("old", "new")]
            for binary in binaries:
                binary.write_bytes(b"mock")
            calls = []

            def mock_eval(args, flags):
                calls.append(args.eval)
                self.assertIn("--blind-track", flags)
                self.assertIn("--no-ble", flags)
                self.assertIn("--no-cold-compass", flags)
                self.assertNotIn("--oracle-start", flags)
                tests = sorted(Path(flags[flags.index("--test") + 1]).iterdir())
                self.assertEqual(len(tests), 2)
                for window in tests:
                    self.assertFalse((window / "truth.csv").exists())
                    self.assertFalse((window / "warm_start.csv").exists())
                track = Path(flags[flags.index("--track-out") + 1])
                track.write_text("session,run,t_ms,est_x,est_y,published,forced_reset\n" + "".join(
                    f"{window.name},{seed},60000,,,0,0\n" for window in tests for seed in (1, 2, 3)))
                field = Path(flags[flags.index("--field-out") + 1])
                field.write_text('{"cellCm":5000,"cols":1,"rows":1,"cells":[0],"sigma":[0]}')

            with patch.object(replay, "evaluator", side_effect=mock_eval):
                small.main([str(root), "--baseline-eval", str(binaries[0]), "--candidate-eval",
                            str(binaries[1]), "--out", str(out)])
            self.assertEqual(calls, binaries)
            report = json.loads(out.read_text())
            self.assertEqual(report["baseline"]["nofix10"]["count"], 6)
            self.assertEqual(report["attempts"], 6)
            self.assertEqual(report["imu_axes"], "legacy_mirrored")
            self.assertNotIn("sim_test_00", out.read_text())
            (d / "meta.json").write_text('{"source":"sim_small","purpose":"test","right_handed_imu":true}')
            with self.assertRaisesRegex(ValueError, "mixed simulated IMU"):
                small.load_sim(root)
            (d / "meta.json").write_text('{"source":"sim_small","purpose":"test","path_model":"different"}')
            with self.assertRaisesRegex(ValueError, "path conventions"):
                small.load_sim(root)
            (d / "meta.json").write_text('{"source":"other","purpose":"test"}')
            with self.assertRaisesRegex(ValueError, "simulated sessions"):
                small.load_sim(root)
            (root / "manifest.json").write_text(json.dumps({**manifest, "drift": "phone"}))
            with self.assertRaisesRegex(ValueError, "drift imu"):
                small.load_sim(root)
