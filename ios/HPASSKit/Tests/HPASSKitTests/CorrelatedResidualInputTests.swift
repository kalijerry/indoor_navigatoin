import Foundation
import XCTest
@testable import HPASSKit

final class CorrelatedResidualInputTests: XCTestCase {
    private typealias Model = CorrelatedResidualModel

    func testParametersRejectUnusableVariancesAndDistances() throws {
        func make(_ white: Double = 1, _ map: Double = 0, _ length: Double = 10,
                  _ drift: Double = 0, _ bias: Double = 0) -> Model.Parameters? {
            Model.Parameters(observationSigmaUT: white, mapErrorSigmaUT: map, correlationLengthCm: length,
                             biasVariancePerMeter: drift, initialBiasSigmaUT: bias)
        }
        XCTAssertNil(make(0))
        XCTAssertNil(make(.leastNonzeroMagnitude))
        XCTAssertNil(make(1, -1))
        XCTAssertNil(make(1, 1, .infinity))
        XCTAssertNil(make(1, 1, 10, -1))
        XCTAssertNil(make(1, 1, 10, 0, .greatestFiniteMagnitude))
        let p = try XCTUnwrap(make())
        XCTAssertNil(p.transition(distanceCm: -1))
        XCTAssertNil(p.transition(distanceCm: .nan))
        XCTAssertNil(p.transition(distanceCm: .infinity))
        XCTAssertNotNil(p.transition(distanceCm: 0))
    }

    func testUnknownCellBaselineUsesTheSameNormalizedDensityAndTrust() throws {
        let p = Model.Parameters.exploratory
        for trust in [1.0, 0.25] {
            let variance = p.initialBiasSigmaUT * p.initialBiasSigmaUT + p.mapErrorSigmaUT * p.mapErrorSigmaUT
                + p.observationSigmaUT * p.observationSigmaUT / trust
            let expected = -0.5 * log(2 * Double.pi * variance) - 0.5
            XCTAssertEqual(try XCTUnwrap(p.expectedInitialLogDensity(trust: trust)), expected, accuracy: 1e-12)
            // For a centered Gaussian, its expected log-density is the score at one σ.
            var state = Model.State(parameters: p)
            let score = try XCTUnwrap(state.observe(residual: variance.squareRoot(), cellSigmaUT: 0,
                                                    parameters: p, trust: trust))
            XCTAssertEqual(score, expected, accuracy: 1e-12)
        }
    }

    func testInvalidObservationsCannotChangeLaterScores() throws {
        let p = Model.Parameters.exploratory
        var state = Model.State(parameters: p)
        _ = try XCTUnwrap(state.observe(residual: 4, cellSigmaUT: 1, parameters: p))
        var reference = state
        for badTrust in [-1.0, 0, 1.001, Double.nan, Double.infinity] {
            XCTAssertNil(state.observe(residual: 10, cellSigmaUT: 1, parameters: p, trust: badTrust))
            XCTAssertNil(p.expectedInitialLogDensity(trust: badTrust))
        }
        // A representable trust can still imply an unrepresentable observation variance.
        XCTAssertNil(state.observe(residual: 0, cellSigmaUT: 1, parameters: p, trust: .leastNonzeroMagnitude))
        XCTAssertNil(p.expectedInitialLogDensity(trust: .leastNonzeroMagnitude))
        XCTAssertNil(state.observe(residual: .nan, cellSigmaUT: 1, parameters: p))
        XCTAssertNil(state.observe(residual: 5, cellSigmaUT: -1, parameters: p))
        XCTAssertNil(state.observe(residual: 5, cellSigmaUT: .infinity, parameters: p))
        let score = try XCTUnwrap(state.observe(residual: -2, cellSigmaUT: 0.1, parameters: p))
        let expected = try XCTUnwrap(reference.observe(residual: -2, cellSigmaUT: 0.1, parameters: p))
        XCTAssertEqual(score, expected)
        XCTAssertEqual(state.biasMean, reference.biasMean)
    }
}
