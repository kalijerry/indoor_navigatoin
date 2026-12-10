import copy
import json
import math
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "research" / "map_refresh"))
from aggregator import aggregate, package_cells
import simulate


def obs(session, residual=(6., 0., 0.), cell_id=0, **kwargs):
    return dict({"cell_id": cell_id, "session_id": session, "confidence": .9,
                 "device_bias": False, "residual_ut": residual}, **kwargs)


def baseline(sigma=(1., 1., 1.)):
    return {0: {"mean_ut": [10., -20., 30.], "sigma_ut": sigma}}


class RefreshTests(unittest.TestCase):
    def test_one_walk_one_vote_then_third_walk_crosses(self):
        cells = baseline()
        walks = [obs("one")] * 100 + [obs("two")]
        before = aggregate(cells, walks)
        self.assertEqual(before["stats"][0]["status"], "insufficient_sessions")
        self.assertEqual(before["counts"]["eligible_cells"], 0)
        self.assertEqual(before["candidates"], [])
        walks.append(obs("three"))
        originals = copy.deepcopy((cells, walks))
        result = aggregate(cells, iter(walks))
        candidate, = result["candidates"]
        self.assertEqual(candidate["proposed_mean_ut"], [16., -20., 30.])
        self.assertEqual((candidate["n_inliers"], candidate["n_sessions"]), (3, 3))
        self.assertAlmostEqual(candidate["confidence"], .9 * 3/4 * 6/7)
        self.assertEqual((cells, walks), originals)
        self.assertEqual(result, aggregate(cells, reversed(walks)))

    def test_robust_within_and_across_walks(self):
        # An isolated spike in A and many frames from faulty D cannot outvote A/B/C.
        rows = [obs("A"), obs("A"), obs("A", (115, 90, 80)), obs("B"), obs("C")]
        rows += [obs("D", (-40, 30, 25))] * 100
        c, = aggregate(baseline(), rows)["candidates"]
        self.assertEqual(c["delta_ut"], [6., 0., 0.])
        self.assertEqual(c["mad_ut"], [0., 0., 0.])
        self.assertEqual((c["n_sessions"], c["n_inliers"]), (4, 3))
        # Smoke test the two-thirds gate: 3 agreements among 5 is not enough.
        rows.append(obs("E", (-40, 30, 25)))
        self.assertEqual(aggregate(baseline(), rows)["stats"][0]["status"], "no_consensus")

    def test_quarantine_order_bad_rows_and_denominators(self):
        rows = [obs("good"), obs("also good"), obs("flagged"), obs("flagged", device_bias=True),
                obs("low", confidence=.79), obs("unknown", cell_id=12),
                obs("bad", residual=(6, float("nan"), 0)), obs("bad", device_bias=None),
                obs("bad", frame="invariant_features"), obs("", confidence=True), None]
        r = aggregate(baseline(), rows)
        self.assertEqual(r["counts"], dict(input_records=11, accepted_records=2, invalid_records=5,
                         biased_records=2, low_confidence_records=1, unmapped_records=1,
                         baseline_cells=1, observed_cells=1, eligible_cells=0, candidate_cells=0))
        self.assertEqual(r["stats"][0]["n_sessions"], 2)
        self.assertEqual(r["candidates"], [])

    def test_effect_uses_map_noise_and_session_dispersion_not_standard_error(self):
        rows = [obs(str(i), (4., 0., 0.)) for i in range(100)]
        r = aggregate(baseline(sigma=(8., .1, .1)), rows)
        self.assertEqual(r["candidates"], [])
        self.assertEqual(r["stats"][0]["effect_size"], .5)
        wide = [obs(str(i), (x, 0, 0)) for i, x in enumerate((0, 2, 6, 10, 12))]
        r = aggregate(baseline(), wide)
        self.assertEqual(r["stats"][0]["status"], "below_effect")
        self.assertAlmostEqual(r["stats"][0]["mad_ut"][0], 4 * 1.4826)
        unchanged = aggregate(baseline(), [obs(str(i), (0, 0, 0)) for i in range(4)])
        self.assertEqual(unchanged["counts"]["eligible_cells"], 1)
        self.assertFalse(unchanged["candidates"])

    def test_real_package_order_support_and_frame_guard(self):
        field = {"cols": 2, "rows": 2, "cells": [[35, -20, 28], None, [42, -22, 35], [35, -20, 28]],
                 "sigma": [[1, 1, 1], None, [2, 1, 1], [1, 1, 1]], "counts": [2, 0, 6, 0]}
        cells = package_cells(field)
        self.assertEqual(list(cells), [2])
        rows = [obs(str(i), (5., 0., 5.), cell_id=2) for i in range(3)]
        with self.assertRaisesRegex(ValueError, "frame"):
            aggregate(cells, rows)
        c, = aggregate(cells, rows, frame="invariant_features")["candidates"]
        self.assertEqual(c["proposed_mean_ut"], [47., -22., 40.])
        self.assertEqual(c["effect_size"], 5.)
        del field["counts"]  # old packages cannot distinguish measured from filled
        self.assertEqual(sorted(package_cells(field)), [0, 2, 3])
        with self.assertRaisesRegex(ValueError, "rows"):
            package_cells(dict(field, rows=3))

    def test_correlated_package_features_do_not_get_three_votes(self):
        rows = [obs(str(i), (2., 2., 2.)) for i in range(4)]
        # The Euclidean displacement is meaningful only for signed map axes.
        self.assertEqual(len(aggregate(baseline((0, 0, 0)), rows)["candidates"]), 1)
        feature = aggregate(baseline(), rows, frame="invariant_features")
        self.assertFalse(feature["candidates"])
        self.assertEqual(feature["stats"][0]["shift_ut"], 2.)
        # Largest absolute shift and largest standardized effect on different axes.
        rows = [obs(str(i), (7., 2.5, 0.)) for i in range(3)]
        self.assertFalse(aggregate(baseline((7, 1, 1)), rows, frame="invariant_features")["candidates"])

    def test_invalid_configuration_fails_before_processing(self):
        for kw in ({"min_sessions": 1}, {"min_sessions": True}, {"noise_floor_ut": 0.},
                   {"min_shift_ut": float("nan")}, {"min_effect": 0}, {"min_confidence": 2},
                   {"frame": "device_xyz"}):
            with self.subTest(kw=kw), self.assertRaises(ValueError):
                aggregate(baseline(), [], **kw)
        with self.assertRaises(ValueError):
            aggregate(baseline(sigma=(-1, 0, 1)), [])


class RefreshStudyTests(unittest.TestCase):
    def test_only_registered_dev_surveys_for_selected_map_can_enter(self):
        def survey(i, **extra):
            name = f"ios_survey_20261112_{100000+i:06d}"
            return dict({"name": name, "file": name + ".zip", "map_id": "test-office",
                         "kind": "survey", "reference": "survey_anchor_registered"}, **extra)

        allowed = [survey(i) for i in range(7)]
        decoys = [survey(10, map_id="wrong"), survey(11, kind="live"),
                  survey(12, reference="survey_anchor_only")]
        manifest = {"id": "office-v1", "status": "approved", "map": {"map_id": "test-office"},
                    "sets": {"dev": list(reversed(allowed)) + decoys, "holdout": [survey(13)]}}
        with patch.object(Path, "read_text", side_effect=lambda **_: json.dumps(manifest)):
            self.assertEqual(simulate.approved_rows(), allowed)
            for bad in (allowed[1], survey(0, name="ios_survey_20261109_100000",
                                          file="ios_survey_20261109_100000.zip")):
                manifest["sets"]["dev"] = [bad] + allowed[1:]
                with self.assertRaises(simulate.StudyError):
                    simulate.approved_rows()

    def test_duplicate_archive_is_not_an_independent_traversal(self):
        # Two different allowed names, but the private cache contains the same file twice.
        rows = [{"name": str(i), "file": f"{i}.zip"} for i in range(7)]
        with patch.object(simulate, "approved_rows", return_value=rows), \
                patch.object(Path, "read_bytes", return_value=b"same bytes"), \
                patch.object(simulate, "survey", return_value=((100, 100), {0: [(40, 0, 40)]})):
            with self.assertRaisesRegex(simulate.StudyError, "Duplicate survey archive"):
                simulate.office_inputs(Path("fake-cache"))

    def test_coverage_selects_patch_not_background_anomaly_or_detector(self):
        dims, walks, _ = simulate.smoke_inputs()
        for j, w in enumerate(walks[3:]):
            # 0,1,6 in the chosen window reach quorum; cell 7 is mapped but seen once.
            keep = {0, 1, 14} | ({6} if j < 3 else set()) | ({7} if j == 0 else set())
            for k in set(w) - keep:
                del w[k]
            # An unrelated strong shift outside that window must remain a false positive.
            w[14] = [(math.hypot(z + 18, h), z + 18, h) for _, z, h in w[14]]
        r = simulate.simulate(dims, walks)
        self.assertEqual((r["map_cells"], r["observed_cells"], r["eligible_cells"]), (18, 5, 4))
        self.assertEqual((r["changed_mapped"], r["changed_eligible"], r["stable_eligible"]), (4, 3, 1))
        self.assertEqual(r["blank"]["candidate_rate_eligible"], .25)
        self.assertEqual((r["injected"]["tp"], r["injected"]["fp"], r["injected"]["tn_eligible"]), (3, 1, 0))
        self.assertEqual(r["injected"]["recall_all_mapped_changed"], .75)
        self.assertEqual(r["paired"]["already_candidates_in_region"], 0)
        self.assertEqual([p["new_tp_vs_blank"] for p in r["prefixes"]], [0, 0, 3, 3])
        self.assertEqual(r["first_new_hit_after_sessions"], 3)


if __name__ == "__main__":
    unittest.main()
