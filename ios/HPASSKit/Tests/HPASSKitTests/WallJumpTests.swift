import XCTest
@testable import HPASSKit

final class WallJumpTests: XCTestCase {
    private let feature = MagneticFeature(total: 48, vertical: -32, horizontal: 36)

    private func map(covered: (Int, Int) -> Bool = { _, _ in true }) -> MagneticFieldMap {
        let cells = (0..<240).map { covered($0 % 30, $0 / 30) ? feature : nil }
        let sigmas = cells.map { $0.map { _ in MagneticFeature(total: 2, vertical: 2, horizontal: 2) } }
        return MagneticFieldMap(widthCm: 1500, heightCm: 400, cellCm: 50, cells: cells, sigmas: sigmas)
    }

    private func corridor() -> WalkableMap {
        WalkableMap(floor: [[Point2(0, 100), Point2(1500, 100), Point2(1500, 300), Point2(0, 300)]],
                    obstacles: [], widthCm: 1500, heightCm: 400)
    }

    private func fixedMotion() -> MagneticConfig {
        var c = MagneticConfig()
        c.initialHeadingBiasSigmaDeg = 0
        c.headingBiasWalkDegPerM = 0
        c.initialScaleSigma = 0
        c.scaleWalkPerM = 0
        c.positionNoiseFraction = 0
        c.positionNoiseFloorCm = 0
        c.randomInjectionConverged = 0
        return c
    }

    func testMotionPenaltyDoesNotCountAsObservationEvidence() {
        for correlated in [false, true] {
            func score(blockedPenalty: Double) -> Double {
                var cfg = fixedMotion()
                cfg.blockedPenalty = blockedPenalty
                cfg.updateDistanceCm = 50
                if correlated { cfg.correlatedLikelihood = .exploratory }
                let l = MagneticLocalizer(field: map(), walkable: corridor(), config: cfg, seed: 5)
                l.reset(start: Point2(725, 275), spreadCm: 0)
                let estimate = l.step(delta: Point2(0, 65), feature: feature)
                XCTAssertEqual(estimate.position.y, 275, accuracy: 1e-8)
                return l.lastLogEvidence
            }
            let noPenalty = score(blockedPenalty: 0)
            XCTAssertTrue(noPenalty.isFinite)
            XCTAssertEqual(score(blockedPenalty: -4), noPenalty, accuracy: 1e-9)
        }
    }

    func testLocalWallRetryKeepsPositionAndReopensHeading() {
        var cfg = fixedMotion()
        cfg.wallStallRecovery = true
        let walk = corridor()
        let l = MagneticLocalizer(field: map(), walkable: walk, config: cfg, seed: 5)
        let start = Point2(725, 275)
        l.reset(start: start, spreadCm: 0)

        let delta = Point2(0, 65)
        XCTAssertLessThan(l.step(delta: delta, feature: nil).position.distance(to: start), 1e-7)
        XCTAssertLessThan(l.step(delta: delta, feature: nil).position.distance(to: start), 1e-7)
        XCTAssertGreaterThan(l.weightedSpread().headingSpreadDeg, 50)
        let next = l.step(delta: delta, feature: nil)
        XCTAssertTrue(next.converged)
        XCTAssertTrue(walk.isWalkable(next.position))
        XCTAssertGreaterThan(next.position.distance(to: start), 5)
        XCTAssertLessThan(next.position.distance(to: start), 65.01)
    }

    func testRelocationNeedsMoreThanAnInterpolatedIsland() {
        let p = Point2(725, 225)
        let sparse = MagneticLocalizer(field: map { $0 == 14 && $1 == 4 }, walkable: corridor())
        XCTAssertNotNil(sparse.field.sample(at: p))
        XCTAssertFalse(sparse.hasRelocationCoverage(at: p))
        let dense = MagneticLocalizer(field: map(), walkable: corridor())
        XCTAssertTrue(dense.hasRelocationCoverage(at: p))
        XCTAssertFalse(dense.hasRelocationCoverage(at: Point2(725, 350)))
    }

    func testWallRetryOnlyEnabledForSmallPDRProfile() {
        XCTAssertTrue(MagneticConfig.liveColdStart(visualOdometry: false, mapAreaM2: 240).wallStallRecovery)
        XCTAssertFalse(MagneticConfig.liveColdStart(visualOdometry: true, mapAreaM2: 240).wallStallRecovery)
        XCTAssertFalse(MagneticConfig.liveColdStart(visualOdometry: false, mapAreaM2: 4000).wallStallRecovery)
    }
}
