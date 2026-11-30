import sys
from pathlib import Path
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
import sequence_offset_audit as audit


def point(session, i):
    return audit.waypoint.Waypoint(session, i, i, 0, 0)


def sample(level):
    return {"status": "available", "vertical": level, "horizontal": level}


class SequenceOffsetAuditTests(unittest.TestCase):
    def test_prior_balances_donors_visits_sessions_and_excludes_missing(self):
        q1, q2, r = point("a", 1), point("a", 2), point("b", 1)
        a, b, c, d, e = [point(f"donor{i}", 1) for i in range(5)]
        features = {p.feature_key: sample(v) for p, v in zip([q1, q2, r, a, b, c, d], [0, 0, 0, 1, 3, 100, 9])}
        features[e.feature_key] = {"status": "no_feature"}
        opportunities = [(q1, a), (q1, b), (q1, c), (q2, a), (r, d), (r, e)]
        result = audit.estimate_prior(opportunities, features)
        self.assertEqual(result["used_pairs"], 5)
        self.assertEqual(result["queries"], 3)
        self.assertEqual(result["query_sessions"], 2)
        self.assertAlmostEqual(result["median_absolute_difference_ut"]["vertical"], 5.5)
        self.assertAlmostEqual(result["tau_ut"]["horizontal"], 5.5 / audit.MAD_TO_SCALE)
        zero = audit.estimate_prior([(q1, q2)], features)
        self.assertEqual(zero["tau_ut"], {"vertical": 1.0, "horizontal": 1.0})

    def test_unresolved_windows_remain_in_denominator_and_three_meter_guard_applies(self):
        def row(baseline1, alternative1, baseline3, alternative3):
            return {"status": "scored",
                    "centered": {"radii": {"100": {"top5": baseline1}, "300": {"top5": baseline3}}},
                    "shrinkage": {"radii": {"100": {"top5": alternative1}, "300": {"top5": alternative3}}}}
        rows = [row(False, True, False, True), row(False, True, True, True), {"status": "variation_blocked"}]
        result = audit.summarize(rows)
        self.assertEqual(result["planned"], 3)
        self.assertEqual(result["top5_paired_changes"]["100"], {"gains": 2, "losses": 0, "both_hit": 0})
        self.assertEqual(result["retention"], "diagnostic_only")
        rows.extend([row(False, False, True, False)] * 2)
        self.assertEqual(audit.summarize(rows)["retention"], "reject_frozen_prior")
