import sys
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
import magnetic_waypoint_repeatability as audit


def waypoint(session, t, x):
    return audit.Waypoint(session, t, t, x, 0)


def feature(value=None):
    if value is None:
        return {"status": "no_feature"}
    return {"status": "available", "timestampMs": 10, "sampleMs": 10, "vertical": value, "horizontal": value}


class MagneticWaypointRepeatabilityTests(unittest.TestCase):
    def test_uses_only_original_waypoints(self):
        with TemporaryDirectory() as temp:
            directory = Path(temp)
            (directory / "anchors.csv").write_text(
                "t_ms,kind,map_x_cm,map_y_cm\n0,align,0,0\n0,start,2,3\n50,interpolated,7,8\n100,reanchor,9,10\n",
                encoding="utf-8",
            )
            rows = audit.read_waypoints(directory)
            self.assertEqual([(p.timestamp_ms, p.position) for p in rows], [(0, (2, 3)), (100, (9, 10))])

    def test_frozen_geometry_uses_other_folds_and_earliest_same_donor_ties(self):
        q = waypoint("query", 1, 0)
        donors = [f"donor{i}" for i in range(20)]
        donor = next(name for name in donors if audit.fold(name) != audit.fold(q.session))
        excluded = next(name for name in donors if audit.fold(name) == audit.fold(q.session))
        near_later, near_earlier = waypoint(donor, 10, 50), waypoint(donor, 9, -50)
        remote_later, remote_earlier = waypoint(donor, 20, 700), waypoint(donor, 19, 800)
        plan, _ = audit.freeze_plan({q.session: [q], donor: [near_later, near_earlier, remote_later, remote_earlier],
                                     excluded: [waypoint(excluded, 2, 0), waypoint(excluded, 3, 750)]})
        pair, = [pair for pair in plan if pair.query == q]
        self.assertEqual((pair.near, pair.remote), (near_earlier, remote_earlier))
        result, _ = audit.evaluate([pair], {
            q.feature_key: feature(0), near_earlier.feature_key: feature(), near_later.feature_key: feature(1),
            remote_earlier.feature_key: feature(9),
        }, [q, near_earlier, remote_earlier])
        self.assertEqual(result["excluded_pair_status_combinations"], {"near:no_feature": 1})
        self.assertEqual(result["scored_pairs"], 0)

    def test_balances_sessions_and_assigns_half_credit_to_ties(self):
        a, b, c = [waypoint(name, 1, 0) for name in ("a", "b", "c")]
        pairs = []
        observations = {p.feature_key: feature(0) for p in (a, b, c)}
        for index, (q, near_value, remote_value) in enumerate([(a, 0, 4)] * 3 + [(b, 4, 0), (c, 4, 4)]):
            near, remote = waypoint(f"donor{index}", 2, 10), waypoint(f"donor{index}", 3, 750)
            observations[near.feature_key], observations[remote.feature_key] = feature(near_value), feature(remote_value)
            pairs.append(audit.Pair(q, near, remote, 10, 750))
        result, _ = audit.evaluate(pairs, observations, [a, b, c])
        self.assertAlmostEqual(result["primary"]["mean_session_win_share"], .5)
        self.assertAlmostEqual(result["primary"]["median_session_delta_ut"], 0)
        self.assertAlmostEqual(result["pooled_pairs_descriptive"]["win_share"], .7)
        self.assertEqual(result["primary"]["session_win_share_counts"], {"above_half": 1, "below_half": 1, "tied": 1})
