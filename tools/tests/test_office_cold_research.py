"""Synthetic blind replays. Neither real surveys nor a Swift build are needed."""
from collections import Counter, defaultdict
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock
from types import SimpleNamespace as Item

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
try:
    import office_cold_research as replay
    import office_cold_sensors as sensors
except ModuleNotFoundError as exc:
    if exc.name != "numpy":
        raise
    replay = None


def match(status, x=25, y=0):
    values = () if status == "no_candidate" else (Item(x_cm=x, y_cm=y),)
    return Item(status=status, candidates=values, reason=None)


def assessment(allowed):
    return {"allow": allowed, "reason": "distinct" if allowed else "remote_better_fit",
            "evidence": "supports_candidate" if allowed else "remote_better_fit"}


@unittest.skipUnless(replay, "magnetic sequence research requires NumPy")
class OfficeColdResearchTests(unittest.TestCase):
    def test_no_compass_or_pose_needed_and_duplicate_imu_does_not_change_prefix(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "imu.csv"
            p.write_text("t_ms,gvx,gvy,gvz,gx,gy,gz,mx,my,mz,heading_deg\n"
                         "10,0,0,9.8,0,0,0,20,0,30,bad\n"
                         "10,0,0,9.8,0,0,0,40,0,10,bad\n"
                         "9,0,0,9.8,0,0,0,40,0,10,bad\n"
                         "110,0,0,9.8,0,0,0,40,0,10,bad\n"
                         "200,0,0,9.8,0,0,0,40,0,nan,bad\n")
            imu = list(sensors.imu_samples(p))
            self.assertEqual([row[0] for row in imu], [10, 110, 200])
            self.assertIsNone(imu[-1][-1])
            steps = [(20, 0, 0), (50, 10, 0), (111, 20, 0), (500, 50, 0)]
            fields, vectors = sensors.query_samples(imu, steps)
            self.assertEqual([(o.t_ms, o.x_cm) for o in fields], [(20, 0), (111, 20)])
            self.assertEqual([o.sample_ms for o in fields], [10, 110])
            self.assertAlmostEqual(fields[0].vertical_ut, 30)
            self.assertAlmostEqual(fields[1].vertical_ut, 20)
            self.assertAlmostEqual(fields[1].horizontal_ut, 30)
            self.assertEqual(vectors[:1], sensors.query_samples(imu[:1], steps[:1])[1])
            self.assertEqual(len(vectors), 2)

    def test_odo_rejects_reference_and_nonmonotonic_clock(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "o.csv"
            clean = "session,run,t_ms,odo_x,odo_y,ref_x,ref_y\na,1,30,500,200,,\n"
            p.write_text(clean + "a,1,50,510,260,,\n")
            self.assertEqual(sensors.odometry(p)["a", 1], [(30, 0, 0), (50, 10, 60)])
            for bad in ["a,1,40,500,200,0,0", "a,1,30,500,200,,", "a,1,40,nan,200,,"]:
                p.write_text(clean + bad + "\n")
                with self.assertRaises(ValueError):
                    sensors.odometry(p)

    def test_training_rotation_accounts_for_clock_and_registration(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / "synthetic"
            directory.mkdir()
            (directory / "meta.json").write_text(json.dumps(
                dict(map_id="test", survey=True, map_origin_offset_cm=[0, 0])))
            (directory / "quality.json").write_text(json.dumps(dict(kept=True, droppedSpansMs=[])))
            (directory / "arkit_pose.csv").write_text("t_ms,x_m,z_m,tracking,qx,qy,qz,qw\n" +
                "".join(f"{i},0,{i/1000},2,0,0,0,1\n" for i in range(0, 4001, 50)))
            (directory / "anchors.csv").write_text(
                "t_ms,kind,map_x_cm,map_y_cm,ar_x_cm,ar_z_cm,heading_rad,note\n"
                "600,start,0,0,0,10,,\n600,heading,0,0,0,10,0,\n")
            (directory / "imu.csv").write_text("t_ms,gvx,gvy,gvz,gx,gy,gz,mx,my,mz\n" +
                "".join(f"{t},9.8,0,0,0,0,0,30,-20,0\n" for t in range(600, 3501, 100)))
            edit = dict(t0Ms=600, t1Ms=3500, pivotX=0, pivotY=0, rotDeg=90, dx=0, dy=0, deleted=False)
            row = dict(name="synthetic", map_id="test", arkit_time_shift_s=.5, registration_segments=[edit])
            samples = sensors.training_session(directory, row, [0, 0])
            self.assertEqual(len(samples), 30)
            for observed, expected in zip(samples[1], (-10, 0, 0, 20, 30), strict=True):
                self.assertAlmostEqual(observed, expected)
            # Even a sub-frame exclusion must break a training trace.
            (directory / "quality.json").write_text(json.dumps(
                dict(kept=True, droppedSpansMs=[[1240, 1250]])))
            tracks = sensors.training_tracks(directory, row, [0, 0])
            self.assertEqual([len(trace) for trace in tracks], [7, 23])
            self.assertEqual([sample for trace in tracks for sample in trace], samples)
            with self.assertRaises(ValueError):
                sensors.training_session(directory, dict(row, name="other"), [0, 0])

    def test_postfilter_cannot_publish_a_missing_frame_or_rewrite_history(self):
        ticks = [0, 100, 200, 300, 400, 500, 600]
        path = Item(times=ticks, steps=[(t, t, 0) for t in ticks],
                    observations=lambda t: [], search=lambda t: Item(vector=match("unique", t)))
        quality = Mock()
        quality.review.side_effect = [assessment(False), assessment(True), assessment(False), assessment(True), assessment(False)]
        source = [replay.cold.Update(t, (t, 0) if t != 300 else None) for t in ticks]
        source[-1] = replay.cold.Update(600, (1200, 0))
        gates = replay.filtered_tracks(source, path, quality, defaultdict(Counter))
        self.assertEqual([r.position is not None for r in gates["quality"]],
                         [False, True, True, False, False, True, False])
        for arm in gates.values():
            for row, base in zip(arm, source, strict=True):
                self.assertIn(row.position, (None, base.position))
        self.assertEqual(source[0].position, (0, 0))
        self.assertIsNone(gates["quality"][0].filter_estimate)

    def test_rolling_rechecks_after_all_other_gates_release_and_can_recover(self):
        ticks = [0, 100, 200, 300, 400, 500, 600, 1200, 1300]
        steps = list(zip(ticks, (0, 99, 100, 150, 200, 210, 220, 230, 240), [0]*len(ticks)))
        search = Mock(side_effect=[Item(vector=m) for m in (
            match("unique"), match("no_candidate"), match("poor_fit"),
            match("unique", 800), match("unique"))])
        path = Item(times=ticks, steps=steps, search=search, observations=lambda t: [])
        reviewer = Mock()
        reviewer.review.return_value = assessment(True)
        frames = [replay.cold.Update(t, (0, 0) if t != 500 else None) for t in ticks]
        tracks = replay.filtered_tracks(frames, path, reviewer, defaultdict(Counter))
        self.assertEqual([args[0][0] for args in search.call_args_list], [0, 200, 400, 600, 1200])
        self.assertEqual(reviewer.review.call_count, 3)
        self.assertEqual([f.t_ms for f in tracks["rolling"] if f.position], [0, 100, 400, 1200, 1300])
        self.assertEqual([f.t_ms for f in tracks["shortlist"] if f.position],
                         [0, 100, 200, 300, 400, 1200, 1300])

    def test_continuity_counts_failed_attempts_and_stops_at_first_arrival(self):
        ref = replay.cold.Reference([(0, 0, 0), (1000, 1000, 0), (1200, 1000, 0)])
        trial = Item(reference=ref, start_ms=0, end_ms=1200)
        frames = [replay.cold.Update(t, pos) for t, pos in (
            (0, None), (200, (300, 0)), (400, None), (600, (1100, 0)),
            (800, None), (1000, (499, 0)), (1100, (1000, 0)))]
        self.assertEqual(replay.continuity(trial, frames, 10),
                         dict(attempts=1, frames=6, published=3, within1m=1, wrong5m=1, interrupted=1))
        self.assertEqual(replay.continuity(trial, frames[:1], 10),
                         dict(attempts=1, frames=1, published=0, within1m=0, wrong5m=0, interrupted=0))
        self.assertEqual(replay.continuity(trial, frames, 20), {})

    def test_one_poor_fit_cannot_release_a_fix_or_extend_its_own_grace(self):
        far = match("poor_fit", 800)
        good = match("unique")
        states = [far, good, far, far, good, match("no_candidate"), good, match("unique", 800),
                  good, far, good, far]
        ticks = [i*100 for i in range(11)] + [1600]
        search = Mock(side_effect=[Item(vector=m) for m in states])
        path = Item(times=ticks, steps=[(t, t, 0) for t in ticks], search=search, observations=lambda t: [])
        reviewer = Mock()
        reviewer.review.return_value = assessment(True)
        source = [replay.cold.Update(t, (0, 0)) for t in ticks]
        tracks = replay.filtered_tracks(source, path, reviewer, defaultdict(Counter))
        self.assertEqual([f.t_ms for f in tracks["rolling"] if f.position], [100, 400, 600, 800, 1000])
        self.assertEqual([f.t_ms for f in tracks["rolling_grace"] if f.position],
                         [100, 200, 400, 600, 800, 900, 1000])

    def test_independent_gates_and_inconclusive_evidence(self):
        p = (0, 0)
        remote = replay.decide(assessment(True), match("unique", 600), p)
        self.assertTrue(remote["quality"])
        self.assertFalse(remote["combined"])
        self.assertFalse(remote["veto"])
        local = replay.decide(assessment(False), match("unique"), p)
        self.assertTrue(local["vector"])
        self.assertFalse(local["combined"])
        self.assertFalse(local["veto"])
        unknown = dict(allow=False, reason="search_truncated", evidence="insufficient")
        result = replay.decide(unknown, match("no_candidate"), p)
        self.assertTrue(result["veto"])
        self.assertFalse(result["combined"])
        self.assertFalse(result["shortlist"])
        self.assertFalse(replay.decide(assessment(True), match("poor_fit"), p)["vector"])

    def test_retrieval_uses_first_arrival_and_preserves_abstentions(self):
        ref = replay.cold.Reference([(0, 0, 0), (1000, 1000, 0), (1200, 1000, 0)])
        session = replay.cold.Session("a", "synthetic", Path("."), (ref,), 0, 1200)
        trial = replay.cold.Trial("w", session, ref, "cold", 0, 1200)
        times = [trial.offset + t for t in (950, 1100)]
        path = Item(times=times, search=Mock(return_value=Item(
            vector=match("poor_fit", 1000), scalar=match("no_candidate"))))
        row = replay.score_retrieval(trial, path)
        path.search.assert_called_once_with(times[0])
        self.assertTrue(row["vector_top1_1m"])
        self.assertFalse(row["vector_unique_correct_1m"])
        self.assertFalse(row["scalar_top3_1m"])
        path.times = [times[1]]
        late = replay.score_retrieval(trial, path)
        self.assertEqual(late["vector_status"], "no_recent_pdr")
        self.assertFalse(late["vector_top1_1m"])

    def test_paired_counts_cannot_silently_swap_sessions_or_seeds(self):
        row = dict(window="w", session="a", seed=1, **dict.fromkeys(replay.KEYS, False))
        for changed in [dict(seed=2), dict(session="b"), dict(window="x"), dict(wrong10=None)]:
            with self.assertRaises(ValueError):
                replay.paired_summary([row], [dict(row, **changed)])
