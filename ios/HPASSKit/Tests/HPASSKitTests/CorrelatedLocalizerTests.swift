import XCTest
@testable import HPASSKit

final class CorrelatedLocalizerTests: XCTestCase {
    private let parameters = CorrelatedResidualModel.Parameters.exploratory
    private let mean = MagneticFeature(total: 36, vertical: 20, horizontal: 30)
    private let observation = MagneticFeature(total: 42, vertical: 31, horizontal: 37)
    private let sigma = MagneticFeature(total: 1, vertical: 1, horizontal: 2)

    private func field(holes: Set<Int> = []) -> MagneticFieldMap {
        let means: [MagneticFeature?] = (0..<16).map { holes.contains($0) ? nil : mean }
        return MagneticFieldMap(widthCm: 1600, heightCm: 100, cellCm: 100,
                                cells: means, sigmas: Array(repeating: sigma, count: means.count))
    }

    private func localizer(holes: Set<Int> = [], resample: Bool = false) -> MagneticLocalizer {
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
        let pf = MagneticLocalizer(field: field(holes: holes), config: cfg)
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

        mutating func score(after cm: Double, trust: Double = 1,
                            bzResidual: Double = 11, bhResidual: Double = 7) throws -> Double {
            let transition = try XCTUnwrap(parameters.transition(distanceCm: cm))
            vertical.predict(transition)
            horizontal.predict(transition)
            let v = try XCTUnwrap(vertical.observe(residual: bzResidual, cellSigmaUT: 1, parameters: parameters, trust: trust))
            let h = try XCTUnwrap(horizontal.observe(residual: bhResidual, cellSigmaUT: 2, parameters: parameters, trust: trust))
            return v + h
        }
    }

    func testC1ProfileScopeAndExplicitOverrides() {
        let areas: [(Double?, Bool)] = [(nil, false), (0, false), (240, true), (1000, true), (1001, false)]
        for (area, small) in areas {
            for odometry in [OdometrySource.pdr, .vio] {
                let expected = small && odometry == .pdr ? parameters : nil
                let live = MagneticConfig.tracking(odometry: odometry, mapAreaM2: area)
                let replay = SessionEvaluator.oracleTrackingConfig(odometry: odometry, mapAreaM2: area)
                XCTAssertEqual(live.correlatedLikelihood, expected)
                XCTAssertEqual(replay.correlatedLikelihood, expected)
                XCTAssertEqual(live.temperCorrelatedTracking, small)
                XCTAssertEqual(replay.temperCorrelatedTracking, small)
                let cold = MagneticConfig.liveColdStart(visualOdometry: odometry == .vio, mapAreaM2: area)
                XCTAssertEqual(cold.correlatedLikelihood, expected)
                XCTAssertFalse(cold.temperCorrelatedTracking)
            }
        }
        var off = SessionEvaluator.oracleTrackingConfig(odometry: .pdr, mapAreaM2: 240) { $0.correlatedLikelihood = nil }
        XCTAssertNil(off.correlatedLikelihood)
        off.applyTrackingOdometry(.vio)
        off.applyTrackingOdometry(.pdr)
        XCTAssertNil(off.correlatedLikelihood)
        var on = off
        on.correlatedLikelihood = parameters
        on.applyTrackingOdometry(.vio)
        XCTAssertEqual(on.correlatedLikelihood, parameters)
    }

    func testSmallMapColdReplayUsesC1UnlessExplicitlyDisabled() throws {
        var reference = Reference(parameters)
        let c1 = try reference.score(after: 0, bzResidual: 0, bhResidual: 0)
        for disableC1 in [false, true] {
            let pf = ShadowLocalizer(field: field(), walkable: nil, useRawMag: false, configure: { cfg in
                cfg.coldStartParticleCount = 20
                if disableC1 { cfg.correlatedLikelihood = nil } // --no-correlated-likelihood
            }, seed: 7, visualOdometry: false, mapAreaM2: 16).localizer
            // No start or motion prior. Three identical readings trigger the first cold update.
            for _ in 0..<3 { pf.step(delta: .zero, feature: mean) }
            // A zero residual has log score 0 in the legacy kernel; C1 includes the log variance.
            XCTAssertEqual(pf.lastLogEvidence, disableC1 ? 0 : c1, accuracy: 1e-10)
        }
    }

    func testTrackingProfileRestartsC1EvidenceAfterVIO() throws {
        var cfg = MagneticConfig.tracking(odometry: .pdr, mapAreaM2: 16)
        cfg.particleCount = 20
        cfg.updateDistanceCm = 0
        let pf = MagneticLocalizer(field: field(), config: cfg, seed: 7)
        pf.reset(start: Point2(750, 50), spreadCm: 0)
        var ref = Reference(parameters)
        let weight = cfg.convergedMagWeight
        let first = try ref.score(after: 0) * weight
        pf.step(delta: .zero, feature: observation)
        XCTAssertEqual(pf.lastLogEvidence, first, accuracy: 1e-10)
        pf.step(delta: .zero, feature: observation)
        XCTAssertEqual(pf.lastLogEvidence, try ref.score(after: 0) * weight, accuracy: 1e-10)
        pf.setOdometry(.vio)
        XCTAssertNil(pf.config.correlatedLikelihood)
        pf.config.updateDistanceCm = 50
        pf.step(delta: .zero, feature: mean) // Partial VIO window must not dilute the next PDR observation.
        pf.setOdometry(.pdr)
        pf.config.updateDistanceCm = 0
        pf.step(delta: .zero, feature: observation)
        XCTAssertEqual(pf.lastLogEvidence, first, accuracy: 1e-10)
    }

    func testTrackingPoseWeightPreservesMassInMapHole() throws {
        let map = MagneticFieldMap(widthCm: 300, heightCm: 100, cellCm: 100,
                                   cells: [observation, mean, nil], sigmas: [sigma, sigma, nil])
        var a = Reference(parameters), b = Reference(parameters)
        let llA = try a.score(after: 0, bzResidual: 0, bhResidual: 0)
        let llB = try b.score(after: 0)
        for enabled in [false, true] {
            var cfg = MagneticConfig.tracking(odometry: .pdr, mapAreaM2: 3)
            cfg.temperCorrelatedTracking = enabled
            cfg.particleCount = 20
            cfg.updateDistanceCm = 0
            cfg.resampleThreshold = 0
            let pf = MagneticLocalizer(field: map, config: cfg, seed: 7)
            pf.reset(start: Point2(50, 50), spreadCm: 0)
            pf.setParticleCloudForTesting { i in Point2(i < 5 ? 50 : (i < 10 ? 150 : 250), 50) }
            pf.step(delta: .zero, feature: observation)
            // The hole keeps its 50% prior mass. Only the odds between mapped poses change.
            let odds = exp((enabled ? cfg.convergedMagWeight : 1) * (llB - llA))
            let mappedX = (50 + 150 * odds) / (1 + odds)
            XCTAssertEqual(pf.particleMean.x, (250 + mappedX) / 2, accuracy: 1e-9)
        }
    }

    func testReacquiringTrackingUsesFullC1Evidence() throws {
        var cfg = MagneticConfig.tracking(odometry: .pdr, mapAreaM2: 16)
        cfg.particleCount = 20
        cfg.updateDistanceCm = 0
        let pf = MagneticLocalizer(field: field(), config: cfg, seed: 7)
        pf.reset(start: Point2(750, 50), spreadCm: 0)
        var ref = Reference(parameters)
        pf.step(delta: .zero, feature: observation)
        XCTAssertEqual(pf.lastLogEvidence, try ref.score(after: 0) * cfg.convergedMagWeight, accuracy: 1e-10)
        pf.carryModeChanged(spreadDeg: nil)
        pf.step(delta: .zero, feature: observation)
        XCTAssertEqual(pf.lastLogEvidence, try ref.score(after: 0), accuracy: 1e-10)
        pf.reset(start: Point2(750, 50), spreadCm: 0) // Clear the carry-mode protection before testing loss.
        pf.declareLost()
        var fresh = Reference(parameters)
        pf.step(delta: .zero, feature: observation)
        XCTAssertEqual(pf.lastLogEvidence, try fresh.score(after: 0), accuracy: 1e-10)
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
