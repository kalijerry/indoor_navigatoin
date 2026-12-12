"""Synthetic frames only. No office data or Swift binary needed."""
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
import office_dev_cold as office  # noqa: E402


class OfficeDevColdTests(unittest.TestCase):
    def setUp(self):
        # Raw time 0 maps to sensor time 500. First start defines the reference
        # even when other start anchors were recorded later in the walk.
        self.files = {
            "meta.json": json.dumps(dict(map_id="test", survey=True, map_origin_offset_cm=[2, 3])),
            "quality.json": json.dumps(dict(kept=True, droppedSpansMs=[])),
            "arkit_pose.csv": ("t_ms,x_m,z_m,tracking\n" +
                               "".join(f"{100*i},0,{i/10},2\n" for i in range(41))).encode(),
            "anchors.csv": (b"t_ms,kind,map_x_cm,map_y_cm,ar_x_cm,ar_z_cm,heading_rad,note\n"
                            b"600,start,1,1,0,10,,\n600,heading,1,1,0,10,0,\n"
                            b"2000,start,900,900,0,150,,\n"),
        }
        edit = dict(t0Ms=600, t1Ms=2500, deleted=False, pivotX=3, pivotY=4, rotDeg=0, dx=0, dy=0)
        self.row = dict(map_id="test", arkit_time_shift_s=.5, registration_segments=[
            edit, dict(edit, t0Ms=2500, t1Ms=4500, rotDeg=90, dx=10, dy=20)])

    def reference(self):
        return office.registered_reference(self.row, self.files, [4, 6])

    def test_clock_origin_rotation_and_half_open_registration(self):
        ref, = self.reference()
        self.assertEqual(len(ref.points), 40)
        self.assertEqual(ref.at(600)[0], (3, 4))
        self.assertEqual(ref.at(2400)[0], (3, 184))
        self.assertAlmostEqual(ref.at(2500)[0][0], -177)
        self.assertAlmostEqual(ref.at(2500)[0][1], 24)
        self.assertAlmostEqual(ref.at(4500)[0][0], -377)

    def test_reference_gaps_split_and_clock_mistakes_fail(self):
        self.files["quality.json"] = json.dumps(dict(kept=True, droppedSpansMs=[[1000, 1600]]))
        first, second = self.reference()
        self.assertEqual((first.times[-1], second.times[0]), (900, 1700))
        self.row["arkit_time_shift_s"] = 0
        with self.assertRaises(ValueError):
            self.reference()

    def test_reviewed_exclusion_between_two_grid_points_breaks_the_walk(self):
        self.files["quality.json"] = json.dumps(dict(kept=True, droppedSpansMs=[[1010, 1020]]))
        first, second = self.reference()
        self.assertEqual((first.times[-1], second.times[0]), (1000, 1100))

    def test_a_fix_while_paused_after_reaching_ten_meters_is_late(self):
        ref = office.cold.Reference([(0, 0, 0), (1000, 1000, 0), (2000, 1000, 0)])
        session = office.cold.Session("test", "synthetic", Path("."), (ref,), 0, 2000)
        trial = office.cold.Trial("window", session, ref, "cold", 0, 2000)
        rows = [office.cold.score_trial(trial, [office.cold.Update(1100, (1000, 0))], lambda _: True)]
        result = office.summary(rows)
        self.assertFalse(rows[0]["first_within1m_by10"])
        self.assertIsNone(result["wrong10_given_publish"]["share"])

    def test_first_report_and_ten_meter_endpoint_are_distinct(self):
        ref = office.cold.Reference([(0, 0, 0), (1000, 1000, 0), (2000, 2000, 0)])
        session = office.cold.Session("test", "synthetic", Path("."), (ref,), 0, 2000)
        trial = office.cold.Trial("window", session, ref, "cold", 0, 2000)
        update = office.cold.Update
        sequences = [[update(100, (800, 0)), update(1000, (1000, 0))],
                     [update(100, (100, 0)), update(1000, None)], []]
        rows = [office.cold.score_trial(trial, updates, lambda _: True) for updates in sequences]
        self.assertNotEqual(rows[0]["within1m_at10"], rows[1]["within1m_at10"])
        result = office.summary(rows)
        self.assertEqual(result["wrong10_given_publish"]["share"], .5)
        self.assertFalse(rows[0]["first_within1m_by10"])
        self.assertTrue(rows[1]["first_within1m_by10"])
        for key in ("first_within1m_by10", "within1m_at10", "active10", "wrong20", "nofix10"):
            self.assertEqual((result[key]["count"], result[key]["n"]), (1, 3))

    def test_blind_test_input_does_not_include_reference_or_training_sensors(self):
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root)
            held = folder / "survey"
            held.mkdir()
            (held / "imu.csv").write_text("t_ms,ax\n0,0\n1000,0\n")
            (held / "arkit_pose.csv").write_text("t_ms,x_m\n0,4\n")
            (held / "anchors.csv").write_text("private")
            ref = office.cold.Reference([(0, 0, 0), (1000, 1000, 0)])
            session = office.cold.Session("walk", "synthetic", held, (ref,), 0, 1000)
            args = office.argparse.Namespace(data=folder, max_starts_per_session=1)
            with patch.object(office.cold, "evaluator") as evaluate, patch.object(office.cold, "load_track", return_value={}):
                with self.assertRaisesRegex(ValueError, "incomplete evaluator"):
                    list(office.run_fold(args, [folder / "build"], session, folder))
            command = evaluate.call_args.args[1]
            self.assertIn("--blind-track", command)
            self.assertIn("--no-ble", command)
            self.assertIn("--no-cold-compass", command)
            self.assertNotIn(str(held), " ".join(command))
            window, = (folder / "cold").iterdir()
            self.assertEqual({p.name for p in window.iterdir()}, {"imu.csv", "arkit_pose.csv"})
            self.assertEqual(len((window / "arkit_pose.csv").read_text().splitlines()), 1)

    def test_held_out_walk_is_never_used_to_build_its_map(self):
        with tempfile.TemporaryDirectory() as root:
            data = Path(root)
            name_list = ["first", "second", "third"]
            floor = data / "map.json"
            floor.write_text(json.dumps(dict(frameId="f", originOffsetCm=[4, 6])))
            self.files["meta.json"] = json.dumps(dict(map_id="test", survey=True, map_origin_offset_cm=[2, 3],
                                                     map_frame_id="f"))
            for name in name_list:
                directory = data / name
                directory.mkdir()
                for key, value in self.files.items():
                    (directory / key).write_bytes(value if isinstance(value, bytes) else value.encode())
                (directory / "imu.csv").write_text("t_ms\n0\n4500\n")
                (directory / "mag_raw.csv").touch()
            manifest = data / "manifest.json"
            manifest.write_text(json.dumps(dict(sets=dict(dev=[dict(self.row, name=n) for n in name_list]))))
            args = office.argparse.Namespace(data=data, office_site="test", max_starts_per_session=2, eval=manifest)
            mask = office.cold.CorridorMask([])
            with (patch.object(office.survey, "MANIFEST", manifest),
                  patch.object(office, "approved_surveys", return_value=("test", name_list)),
                  patch.object(office.cold, "private_mask", return_value=(mask, "test")),
                  patch.object(office, "run_fold", return_value=[]) as fold):
                office.run(args)
            self.assertEqual(fold.call_count, len(name_list))
            for call, name in zip(fold.call_args_list, name_list):
                _, training, session, _ = call.args
                self.assertEqual(session.directory.name, name)
                self.assertEqual({p.name for p in training}, set(name_list) - {name})
