import Foundation
import XCTest
@testable import HPASSKit

final class CorrelatedResidualTests: XCTestCase {
    private struct Sample {
        let distance: Double
        let residual: Double
        let cellSigma: Double
        let trust: Double
    }

    // Direct multivariate normal density of a selected observation vector. This
    // uses the Brownian minimum kernel and stationary exponential kernel in
    // closed form, then Cholesky factorization; it never runs a Kalman filter.
    private func jointLogLikelihood(_ samples: [Sample], initialBiasVariance: Double,
                                    driftVariancePerCm: Double, mapVariance: Double,
                                    correlationCm: Double, whiteVariance: Double) -> Double {
        let n = samples.count
        var lower = Array(repeating: Array(repeating: 0.0, count: n), count: n)
        for i in samples.indices {
            for j in 0...i {
                let a = samples[i], b = samples[j]
                var value = initialBiasVariance + driftVariancePerCm * min(a.distance, b.distance)
                value += mapVariance * exp(-abs(a.distance - b.distance) / correlationCm)
                if i == j { value += (whiteVariance + a.cellSigma * a.cellSigma) / a.trust }
                for k in 0..<j { value -= lower[i][k] * lower[j][k] }
                lower[i][j] = i == j ? sqrt(value) : value / lower[j][j]
            }
        }
        var whitened = [Double](repeating: 0, count: n)
        var score = -0.5 * Double(n) * log(2 * Double.pi)
        for i in samples.indices {
            var value = samples[i].residual
            for k in 0..<i { value -= lower[i][k] * whitened[k] }
            whitened[i] = value / lower[i][i]
            score -= log(lower[i][i]) + 0.5 * whitened[i] * whitened[i]
        }
        return score
    }

    func testPredictiveScoresMatchDenseGaussianAtEveryObservedPrefix() throws {
        let params = try XCTUnwrap(CorrelatedResidualModel.Parameters(observationSigmaUT: 1.2, mapErrorSigmaUT: 2.4,
                correlationLengthCm: 180, biasVariancePerMeter: 0.7, initialBiasSigmaUT: 3))
        let steps: [(distanceCm: Double, residual: Double?, sigma: Double, trust: Double)] = [
            (0, 5.0, 0.2, 1), (23, 4.1, 1.7, 0.35), (23, 6.3, 0.3, 1), (60, nil, 0, 0),
            (170, nil, 0, 0), (225, 5.7, 0.9, 0.6), (275, -2.3, 0, 1), (620, 2.1, 2.5, 0.9)
        ]
        var state = CorrelatedResidualModel.State(parameters: params)
        var samples: [Sample] = [], lastDistance = 0.0, previousLogLikelihood = 0.0
        for step in steps {
            let transition = try XCTUnwrap(params.transition(distanceCm: step.distanceCm - lastDistance))
            state.predict(transition)
            lastDistance = step.distanceCm
            guard let residual = step.residual else { continue }
            samples.append(Sample(distance: step.distanceCm, residual: residual, cellSigma: step.sigma, trust: step.trust))
            let actual = try XCTUnwrap(state.observe(residual: residual, cellSigmaUT: step.sigma, parameters: params,
                                                     trust: step.trust))
            let expected = jointLogLikelihood(samples, initialBiasVariance: 9, driftVariancePerCm: 0.007,
                                              mapVariance: 2.4 * 2.4, correlationCm: 180, whiteVariance: 1.2 * 1.2)
            XCTAssertEqual(actual, expected - previousLogLikelihood, accuracy: 1e-9, "at \(step.distanceCm) cm")
            previousLogLikelihood = expected
        }
    }

    func testConstantBiasLimitAndRestart() throws {
        let params = try XCTUnwrap(CorrelatedResidualModel.Parameters(observationSigmaUT: 1, mapErrorSigmaUT: 0,
                correlationLengthCm: 90, biasVariancePerMeter: 0, initialBiasSigmaUT: 4))
        var state = CorrelatedResidualModel.State(parameters: params)
        let first = try XCTUnwrap(state.observe(residual: 6, cellSigmaUT: 0, parameters: params))
        var sum = first
        for _ in 1..<5 {
            state.predict(try XCTUnwrap(params.transition(distanceCm: 50)))
            sum += try XCTUnwrap(state.observe(residual: 6, cellSigmaUT: 0, parameters: params))
        }
        // Integrating one shared bias gives I + 16·11ᵀ. Its eigenvalue along
        // the constant-residual direction is 1 + 5·16; the others all equal 1.
        let eigenvalue = 81.0
        let expected = -0.5 * (5 * log(2 * Double.pi) + log(eigenvalue) + 5 * 36 / eigenvalue)
        XCTAssertEqual(sum, expected, accuracy: 1e-10)
        var restarted = CorrelatedResidualModel.State(parameters: params)
        let afterRestart = try XCTUnwrap(restarted.observe(residual: 6, cellSigmaUT: 0, parameters: params))
        XCTAssertEqual(afterRestart, first)
    }

    func testMissingOrInvalidMeasurementsDoNotAlterConditionalHistory() throws {
        let params = try XCTUnwrap(CorrelatedResidualModel.Parameters(observationSigmaUT: 1, mapErrorSigmaUT: 2,
                correlationLengthCm: 100, biasVariancePerMeter: 0.1, initialBiasSigmaUT: 4))
        var state = CorrelatedResidualModel.State(parameters: params)
        _ = try XCTUnwrap(state.observe(residual: 7, cellSigmaUT: 1, parameters: params))
        var control = state
        XCTAssertNil(state.observe(residual: .nan, cellSigmaUT: 1, parameters: params))
        XCTAssertNil(state.observe(residual: 3, cellSigmaUT: -1, parameters: params))
        XCTAssertNil(state.observe(residual: 3, cellSigmaUT: .infinity, parameters: params))
        state.predict(try XCTUnwrap(params.transition(distanceCm: 30)))
        state.predict(try XCTUnwrap(params.transition(distanceCm: 45)))
        control.predict(try XCTUnwrap(params.transition(distanceCm: 75)))
        let actual = try XCTUnwrap(state.observe(residual: 2, cellSigmaUT: 0.5, parameters: params))
        let expected = try XCTUnwrap(control.observe(residual: 2, cellSigmaUT: 0.5, parameters: params))
        XCTAssertEqual(actual, expected, accuracy: 1e-12)
    }

    func testZeroResidualStillPaysForUncertainty() throws {
        let params = try XCTUnwrap(CorrelatedResidualModel.Parameters(observationSigmaUT: 1, mapErrorSigmaUT: 0,
                correlationLengthCm: 80, biasVariancePerMeter: 0, initialBiasSigmaUT: 0))
        var narrow = CorrelatedResidualModel.State(parameters: params)
        var wide = narrow
        let a = try XCTUnwrap(narrow.observe(residual: 0, cellSigmaUT: 0, parameters: params))
        let b = try XCTUnwrap(wide.observe(residual: 0, cellSigmaUT: 2, parameters: params))
        XCTAssertEqual(a - b, 0.5 * log(5.0), accuracy: 1e-12)
        XCTAssertNil(params.transition(distanceCm: -1))
        XCTAssertNil(params.transition(distanceCm: .infinity))
    }
}
