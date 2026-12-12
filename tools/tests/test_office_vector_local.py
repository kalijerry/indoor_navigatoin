"""Synthetic checks for the contract between ranking, corrections and scoring."""
from dataclasses import replace
from pathlib import Path
import sys
from types import SimpleNamespace as Item
import unittest
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lab"))
try:
    from blind_vector_sequence import Candidate, MatchResult
    import office_vector_local as local
except ModuleNotFoundError as exc:
    if exc.name != "numpy":
        raise
    local = None


@unittest.skipUnless(local, "three-axis localization needs NumPy")
class OfficeVectorTests(unittest.TestCase):
    def setUp(self):
        self.seed = Candidate(1000, 100, 0, 1, 2, 1)
        self.match = MatchResult("unique", (self.seed,))
        self.geometry = Mock()
        self.geometry.allows.return_value = True
        self.geometry.allows_correction.return_value = True

    def proposals(self, status="unique", times=(60900, 61001)):
        path = Item(times=list(times), search=Mock(return_value=Item(vector=replace(self.match, status=status))),
                    query=Mock(return_value=object()))
        grid, trace = Mock(), Mock()
        grid.refine.return_value = replace(self.seed, x_cm=1040)
        trace.refine.return_value = replace(self.seed, x_cm=960)
        return local.Proposals(path, self.geometry, grid, trace)

    def trial(self):
        ref = local.cold.Reference([(0, 0, 100), (1000, 1000, 100), (1200, 1000, 100)])
        session = local.cold.Session("s", "synthetic", Path("."), (ref,), 0, 1200)
        return local.cold.Trial("w", session, ref, "cold", 0, 1200)

    def test_shifted_grid_keeps_blind_windows_and_original_defaults(self):
        trial = self.trial()
        starts = lambda **kw: [s for _, mode, s, _ in local.cold.choose_trials(trial.session, 0, **kw)
                               if mode == "cold"]
        self.assertEqual(starts(), [0, 200, 400, 600, 800, 1000])
        self.assertEqual(starts(start_offset_cm=100), [100, 300, 500, 700, 900])
        for offset in (-1, 200):
            with self.assertRaises(ValueError):
                starts(start_offset_cm=offset)

    def test_no_missing_frames_or_unconfirmed_matches_become_fixes(self):
        frames = [local.cold.Update(100, None), local.cold.Update(300, (910, 100))]
        for status in ("ambiguous", "poor_fit", "insufficient_query", "no_rival"):
            proposals = self.proposals(status)
            for track in local.shadows(frames, proposals).values():
                self.assertEqual(track, frames)
            proposals.path.search.assert_called_once_with(300)
            proposals.grid.refine.assert_not_called()

    def test_midpoints_keep_release_timing_and_do_not_change_source_or_search(self):
        proposals = self.proposals()
        frames = [local.cold.Update(10, None), local.cold.Update(100, (900, 100)), local.cold.Update(110, None)]
        tracks = local.shadows(frames, proposals)
        self.assertEqual(set(tracks), {"coarse", "continuous", "trace", "consensus"})
        for k, expected in [("coarse", 950), ("continuous", 970), ("trace", 930), ("consensus", 950)]:
            self.assertEqual([f.position for f in tracks[k]], [None, (expected, 100), None])
            self.assertEqual([f.t_ms for f in tracks[k]], [10, 100, 110])
        self.assertEqual(frames[1].position, (900, 100))
        self.assertEqual(self.match.candidates[0], self.seed)

    def test_distance_and_obstacles_prevent_corrections(self):
        start = (850, 100)
        self.assertEqual(local.corrected_position(start, self.seed, self.seed, self.geometry), (925, 100))
        self.assertEqual(local.corrected_position(start, self.seed, replace(self.seed, x_cm=1001),
                                                  self.geometry), start)
        self.assertEqual(local.corrected_position(start, replace(self.seed, x_cm=1010), self.seed,
                                                  self.geometry), start)
        frames = [local.cold.Update(100, start)]
        self.geometry.allows_correction.return_value = False
        for track in local.shadows(frames, self.proposals()).values():
            self.assertEqual(track, frames)
        self.geometry.allows_correction.return_value = True
        self.geometry.allows.return_value = False
        for track in local.shadows(frames, self.proposals()).values():
            self.assertEqual(track, frames)

    def test_previous_shadow_position_limits_next_move_but_not_new_lock(self):
        frames = [local.cold.Update(10, (600, 100)), local.cold.Update(250, (900, 100)),
                  local.cold.Update(1100, (900, 100))]
        self.assertEqual([f.position for f in local.shadows(frames, self.proposals())["coarse"]],
                         [(600, 100), (900, 100), (950, 100)])

    def test_first_arrival_cut_has_no_future_queries_and_abstentions_stay_in_denominator(self):
        trial = self.trial()
        first = self.proposals("poor_fit")
        hit = local.retrieval(trial, first, 10)
        first.path.search.assert_called_once_with(60900)
        self.assertTrue(hit["trace"]["within1m"])
        self.assertFalse(hit["trace"]["unique_correct"])
        late = self.proposals(times=[60499, 61001])
        miss = local.retrieval(trial, late, 10)
        late.path.search.assert_not_called()
        self.assertIsNone(local.retrieval(trial, late, 20))
        summary = local.summarize_retrieval([hit, miss])["trace"]
        self.assertEqual(summary["within1m"]["share"], .5)
        self.assertEqual(summary["errors_m"]["n"], 1)
        self.assertEqual(summary["status"], dict(no_recent_pdr=1, poor_fit=1))

    def test_rejected_geometry_falls_back_for_ranking_only(self):
        proposals = self.proposals()
        self.geometry.allows.return_value = False
        item = local.retrieval(self.trial(), proposals, 10)["trace"]
        self.assertTrue(item["blocked"])
        self.assertEqual(item["error"], 0)
        self.assertFalse(item["moved"])


if __name__ == "__main__":
    unittest.main()
