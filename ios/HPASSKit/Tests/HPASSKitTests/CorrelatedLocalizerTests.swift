import XCTest
@testable import HPASSKit

final class CorrelatedLocalizerTests: XCTestCase {
    private let parameters = CorrelatedResidualModel.Parameters.exploratory
    private let mean = MagneticFeature(total: 36, vertical: 20, horizontal: 30)
    private let observation = MagneticFeature(total: 42, vertical: 31, horizontal: 37)
    private let sigma = MagneticFeature(total: 1, vertical: 1, horizontal: 2)

    private func localizer(holes: Set<Int> = [], resample: Bool = false) -> MagneticLocalizer {
        let means: [MagneticFeature?] = (0..<16).map { holes.contains($0) ? nil : mean }
        let field = MagneticFieldMap(widthCm: 1600, heightCm: 100, cellCm: 100,
                                     cells: means, sigmas: Array(repeating: sigma, count: means.count))
        var cfg = MagneticConfig()
        cfg.correlatedLikelihood = parameters
        cfg.particleCount = 20
        cfg.coldStartParticleCount = 20
        cfg.updateDistanceCm = resample ? 0 : 50
        cfg.resampleThreshold = resample ? 1.1 : 0
        cfg.randomInjectionConverged = resample ? 0.5 : 0
        cfg.roughenCm = 0
        cfg.initialHeadingBiasSigmaDeg = 0
        cfg.headingBiasWalkDegPerM = 0
        cfg.initialScaleSigma = 0
        cfg.scaleWalkPerM = 0
        cfg.positionNoiseFraction = 0
        cfg.positionNoiseFloorCm = 0
        let pf = MagneticLocalizer(field: field, config: cfg)
        pf.reset(start: Point2(50, 50), spreadCm: 0)
        return pf
    }

    private struct Reference {
        var vertical: CorrelatedResidualModel.State
        var horizontal: CorrelatedResidualModel.State
        let parameters: CorrelatedResidualModel.Parameters

        init(_ parameters: CorrelatedResidualModel.Parameters) {
            self.parameters = parameters
            vertical = .init(parameters: parameters)
            horizontal = vertical
        }

        mutating func score(after cm: Double, trust: Double = 1) throws -> Double {
            let transition = try XCTUnwrap(parameters.transition(distanceCm: cm))
            vertical.predict(transition)
            horizontal.predict(transition)
            let v = try XCTUnwrap(vertical.observe(residual: 11, cellSigmaUT: 1, parameters: parameters, trust: trust))
            let h = try XCTUnwrap(horizontal.observe(residual: 7, cellSigmaUT: 2, parameters: parameters, trust: trust))
            return v + h
        }
    }

    func testEvidenceUsesActualTravelThroughHoleAndUntrustedIntervals() throws {
        let pf = localizer(holes: [3, 4])
        var reference = Reference(parameters)
        pf.step(delta: Point2(100, 0), feature: observation)
        XCTAssertEqual(pf.lastLogEvidence, try reference.score(after: 100), accuracy: 1e-10)
        pf.step(delta: Point2(200, 0), feature: observation) // x=350 lies in a map hole.
        let expectedHole = try XCTUnwrap(parameters.expectedInitialLogDensity())
        XCTAssertEqual(pf.lastLogEvidence, 2 * expectedHole, accuracy: 1e-10)
        pf.step(delta: Point2(75, 0), feature: nil)
        pf.step(delta: Point2(125, 0), feature: observation, trust: 0)
        let otherTotal = MagneticFeature(total: 9000, vertical: observation.vertical, horizontal: observation.horizontal)
        pf.step(delta: Point2(100, 0), feature: otherTotal, trust: 0.25)
        XCTAssertEqual(pf.lastLogEvidence, try reference.score(after: 500, trust: 0.25), accuracy: 1e-10)
        pf.declareLost()
        var fresh = Reference(parameters)
        pf.step(delta: Point2(75, 0), feature: observation)
        XCTAssertEqual(pf.lastLogEvidence, try fresh.score(after: 75), accuracy: 1e-10)
    }

    func testResamplingKeepsParentHistoryAndRestartsInjectedParticles() throws {
        let pf = localizer(resample: true)
        var parent = Reference(parameters)
        let first = try parent.score(after: 0)
        pf.step(delta: .zero, feature: observation)
        XCTAssertEqual(pf.lastLogEvidence, first, accuracy: 1e-10)
        // The forced resample copies ten existing hypotheses and creates ten global seeds.
        let inherited = try parent.score(after: 0)
        let mixture = log(0.5 * exp(inherited) + 0.5 * exp(first))
        pf.step(delta: .zero, feature: observation)
        XCTAssertEqual(pf.lastLogEvidence, mixture, accuracy: 1e-10)
    }
}
