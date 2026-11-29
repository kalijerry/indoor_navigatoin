import unittest

import numpy as np

import vecseq


def stationary(xy, value):
    return {"xy": np.repeat([xy], 3, axis=0),
            "S": np.repeat([value], 3, axis=0),
            "V": np.repeat([value], 3, axis=0)}


def replay(near, far, query):
    """Map two separated parallel tracks with one stationary survey per cell."""
    sessions = []
    x = np.arange(len(query)) * vecseq.CS + vecseq.CS / 2
    for y, signal in [(0.25, near), (5.25, far)]:
        if signal is not None:
            for px, value in zip(x, signal):
                sessions.append(stationary([px, y], value))
    xy = np.column_stack((x, np.full(len(x), 0.25)))
    sessions.append({"xy": xy, "S": query, "V": query})
    return vecseq.evaluate_sessions(sessions, 3, "S", rotations=[0.])


class SequenceDiagnosticTests(unittest.TestCase):
    def setUp(self):
        t = np.arange(7.)
        self.one = np.column_stack((t ** 2, np.sin(t), t % 3))
        self.two = np.column_stack((-t ** 2, np.cos(t), t % 2))

    def test_last_window_and_clear_correct_winner(self):
        counts = replay(self.one, self.two, self.one)
        self.assertEqual((counts.windows, counts.truth_covered, counts.correct_unique), (1, 1, 1))
        self.assertEqual((counts.wrong_unique, counts.abstained), (0, 0))

    def test_wrong_confident_winner_counted_with_or_without_truth_coverage(self):
        for near, expected_coverage in [(self.one, 1), (None, 0)]:
            # With no mapped rival the matcher abstains; add a third, wrong but surveyed,
            # track to permit spatial competition when the actual track is unmapped.
            if near is not None:
                counts = replay(near, self.two, self.two)
            else:
                x = np.arange(7.) * vecseq.CS + 0.25
                sessions = [stationary([px, y], v) for y, seq in [(5.25, self.two), (10.25, self.one)]
                            for px, v in zip(x, seq)]
                sessions.append({"xy": np.column_stack((x, np.full(7, -0.01))),
                                 "S": self.two, "V": self.two})
                counts = vecseq.evaluate_sessions(sessions, 3, "S", rotations=[0.])
            self.assertEqual((counts.windows, counts.truth_covered, counts.wrong_unique),
                             (1, expected_coverage, 1))
            self.assertEqual((counts.correct_unique, counts.abstained), (0, 0))

    def test_equal_perfect_matches_abstain_even_if_one_is_truth(self):
        counts = replay(self.one, self.one, self.one)
        self.assertEqual((counts.windows, counts.abstained, counts.correct_unique, counts.wrong_unique),
                         (1, 1, 0, 0))
        self.assertEqual((counts.no_candidate, counts.no_rival), (0, 0))

    def test_veto_requires_two_unique_fixes_strictly_more_than_two_metres_apart(self):
        vector = (np.array([1., 0.]), "unique")
        for scalar in [(None, "no_candidate"), (np.array([9., 0.]), "no_rival"),
                       (np.array([9., 0.]), "ambiguous"), (np.array([3., 0.]), "unique")]:
            result = vecseq.vector_with_scalar_veto(vector, scalar)
            self.assertIs(result, vector)
        position, status = vecseq.vector_with_scalar_veto(vector, (np.array([3.01, 0.]), "unique"))
        np.testing.assert_array_equal(position, vector[0])
        self.assertEqual(status, "scalar_veto")
        uncertain_vector = (vector[0], "ambiguous")
        self.assertIs(vecseq.vector_with_scalar_veto(uncertain_vector, (vector[0], "unique")),
                      uncertain_vector)

    def test_paired_replay_counts_both_cost_and_benefit_of_veto(self):
        x = np.arange(7.) * vecseq.CS + 0.25
        training = [stationary([px, y], v) for y, seq in [(0.25, self.one), (5.25, self.two)]
                    for px, v in zip(x, seq)]
        xy = np.column_stack((x, np.full(7, 0.25)))
        # The two features deliberately disagree. The test holds the decision rule
        # fixed while changing which of the two unique fixes happens to be correct.
        for scalar, vector, expected_raw in [(self.one, self.two, (0, 1)),
                                             (self.two, self.one, (1, 0))]:
            sessions = training + [{"xy": xy, "S": scalar, "V": vector}]
            arms = vecseq.evaluate_arms(sessions, 3, rotations=[0.])
            for key in ("S", "V"):
                self.assertEqual(arms[key], vecseq.evaluate_sessions(sessions, 3, key, [0.]))
            v, gated = arms["V"], arms[vecseq.VETO_ARM]
            self.assertEqual((v.correct_unique, v.wrong_unique), expected_raw)
            self.assertEqual((gated.windows, gated.correct_unique, gated.wrong_unique, gated.abstained),
                             (1, 0, 0, 1))
            self.assertEqual((gated.best_correct, gated.truth_covered), (v.best_correct, v.truth_covered))

        # When both representations confidently alias to the same wrong track,
        # correlated agreement does not validate the endpoint.
        arms = vecseq.evaluate_arms(training + [{"xy": xy, "S": self.two, "V": self.two}],
                                    3, rotations=[0.])
        self.assertEqual(arms[vecseq.VETO_ARM].wrong_unique, 1)

    def test_no_rival_and_empty_training_are_distinct_abstentions(self):
        only = replay(self.one, None, self.one)
        self.assertEqual((only.windows, only.no_rival, only.abstained), (1, 1, 1))
        empty = replay(None, None, self.one)
        self.assertEqual((empty.windows, empty.no_candidate, empty.abstained), (1, 1, 1))

    def test_confidence_uses_distance_from_winner_even_with_intervening_alias(self):
        endpoints = np.array([[0., 0.], [2., 0.], [4., 0.], [9., 0.]])
        # If truth is x=2, the old truth-centred ratio is 2/1; x=4 is a competing
        # spatial solution 4 m from the winner and has RMS almost as low.
        winner, status = vecseq.decide(endpoints, np.array([1., 1.4, 1.03, 2.]))
        np.testing.assert_array_equal(winner, [0., 0.])
        self.assertEqual(status, "ambiguous")

    def test_below_zero_and_outside_map_do_not_index_or_wrap(self):
        shape = (2, 2)
        xy = np.array([[-0.01, 0.25], [0.25, -0.01], [1., 0.], [0.25, np.nan], [0., 0.]])
        _, _, inside = vecseq.indices(xy, shape)
        np.testing.assert_array_equal(inside, [False, False, False, False, True])
        invalid = stationary([-0.01, 0.25], [1., 2., 3.])
        self.assertTrue(np.isnan(vecseq.grid([invalid], "S", shape)).all())

    def test_batched_vector_scores_match_dense_scalar_reference_for_every_heading(self):
        rng = np.random.default_rng(17)
        field = rng.standard_normal((8, 15, 3))
        field[2, 4] = np.nan
        endpoints = (np.argwhere(np.isfinite(field[..., 0]))[:, ::-1] + 0.5) * vecseq.CS
        offsets = np.array([[-1.5, -0.5], [-1., -0.5], [-0.5, 0.], [0., 0.]])
        observed = rng.standard_normal((4, 3))
        angles = [0., 0.7, -1.2]
        actual = vecseq.score_endpoints(field, endpoints, offsets, observed, "V", angles, batch_size=3)
        expected = np.full(len(endpoints), np.inf)
        for k, endpoint in enumerate(endpoints):
            for angle in angles:
                c, s = np.cos(angle), np.sin(angle)
                rotation = np.array([[c, -s], [s, c]])
                residuals = []
                for xy, f in zip(offsets, observed):
                    col, row = np.floor((endpoint + rotation @ xy) / vecseq.CS).astype(int)
                    if 0 <= row < field.shape[0] and 0 <= col < field.shape[1] and np.isfinite(field[row, col]).all():
                        residuals.append(field[row, col] - np.r_[rotation @ f[:2], f[2]])
                if len(residuals) >= 0.8 * len(observed):
                    residuals = np.asarray(residuals)
                    rms = np.sqrt(np.square(residuals - residuals.mean(axis=0)).mean())
                    expected[k] = min(expected[k], rms)
        np.testing.assert_allclose(actual, expected, rtol=1e-12, atol=1e-12)


if __name__ == "__main__":
    unittest.main()

