import Foundation
import XCTest
@testable import HPASSKit

final class WalkingDirectionTests: XCTestCase {
    private enum Scenario: Equatable {
        case rotatePhone, sideways, turnBody
    }

    private func run(_ scenario: Scenario, enabled: Bool = true) -> [FusionOutput] {
        var cfg = FusionConfig.live(hasCorridors: false, compass: false, mapAreaM2: 500)
        cfg.walkingDirectionPDR = enabled
        cfg.outputIntervalMs = 0
        let engine = FusionEngine(corridors: [], config: cfg)
        // The coordinate frame is seeded with phone yaw, not the walking direction.
        engine.setInitialPosition(.zero, headingRad: scenario == .sideways ? .pi / 2 : 0)

        var out: [FusionOutput] = []
        for i in 0...650 {
            let t = Double(i) * 0.02
            let turnProgress = min(max((t - 5.2) / 0.8, 0), 1)
            let turn = (Double.pi / 2) * turnProgress
            let turnRate = (5.2...6.0).contains(t) ? Double.pi / 1.6 : 0
            let body = scenario == .turnBody ? turn : 0
            let phone = scenario == .sideways ? Double.pi / 2 : turn
            let phase = 2 * Double.pi * t / 0.60
            let forwardAccel = -1.6 * sin(phase)
            let inward = scenario == .turnBody ? 1.1 * turnRate : 0
            let worldX = -sin(body) * forwardAccel - cos(body) * inward
            let worldY = cos(body) * forwardAccel - sin(body) * inward
            let worldZ = FusionMath.gravity + 2.5 * cos(phase)
            let ax = cos(phone) * worldX + sin(phone) * worldY
            let ay = -sin(phone) * worldX + cos(phone) * worldY
            // Additional constant pitch in the sideways condition.
            let pitch = scenario == .sideways ? .pi / 5 : 0
            let gyro = scenario == .sideways ? 0 : turnRate
            let sample = IMUSample(tMs: Int64(i * 20), ax: ax,
                                   ay: cos(pitch) * ay + sin(pitch) * worldZ,
                                   az: -sin(pitch) * ay + cos(pitch) * worldZ,
                                   gx: 0, gy: sin(pitch) * gyro, gz: cos(pitch) * gyro,
                                   mx: 0, my: 0, mz: 0,
                                   gravity: (0, sin(pitch) * FusionMath.gravity, cos(pitch) * FusionMath.gravity))
            if let row = engine.process(sample) { out.append(row) }
        }
        return out
    }

    private func displacement(_ rows: [FusionOutput], after ms: Int64) throws -> Point2 {
        let start = try XCTUnwrap(rows.first { $0.tMs >= ms })
        let end = try XCTUnwrap(rows.last)
        XCTAssertGreaterThan(end.stepCount - start.stepCount, 6)
        return end.position - start.position
    }

    func testStraightWalkDoesNotFollowNinetyDegreePhoneRotation() throws {
        let filtered = run(.rotatePhone)
        let d = try displacement(filtered, after: 4_500)
        XCTAssertGreaterThan(d.y, 450)
        XCTAssertLessThan(abs(d.x), 30)
        XCTAssertTrue(filtered.contains { row in
            row.tMs > 5_200 && row.tMs < 6_100
                && (row.walkingDirection?.sigmaRad ?? 0) >= FusionMath.radians(40)
        })
        let legacy = run(.rotatePhone, enabled: false)
        let old = try displacement(legacy, after: 4_500)
        XCTAssertGreaterThan(old.x, 350)
        XCTAssertNil(legacy.last?.walkingDirection)
    }

    func testSidewaysAndTiltedFromStartConvergesToTravelDirection() throws {
        let rows = run(.sideways)
        let d = try displacement(rows, after: 3_000)
        XCTAssertGreaterThan(d.y, 550)
        XCTAssertLessThan(abs(d.x), 30)
        let motion = try XCTUnwrap(rows.last?.walkingDirection)
        XCTAssertLessThan(motion.sigmaRad, FusionMath.radians(20))
    }

    func testRealBodyTurnChangesTravelDirection() throws {
        let rows = run(.turnBody)
        let d = try displacement(rows, after: 7_500)
        XCTAssertGreaterThan(d.x, 350)
        XCTAssertLessThan(abs(d.y), 80)
    }

    func testOnlySmallMapRelativeLiveProfileEnablesGaitByDefault() {
        XCTAssertTrue(FusionConfig.live(hasCorridors: false, compass: false, mapAreaM2: 1000).walkingDirectionPDR)
        XCTAssertFalse(FusionConfig.live(hasCorridors: false, compass: false, mapAreaM2: 1001).walkingDirectionPDR)
        XCTAssertFalse(FusionConfig.live(hasCorridors: false, compass: true, mapAreaM2: 500).walkingDirectionPDR)
        XCTAssertFalse(FusionConfig().walkingDirectionPDR)
    }

    func testUncertainGaitSpreadsParticlesWithoutChangingMapBias() {
        let field = MagneticFieldMap(widthCm: 2000, heightCm: 2000, cellCm: 50,
                                     cells: Array(repeating: nil, count: 40 * 40),
                                     sigmas: Array(repeating: nil, count: 40 * 40))
        var cfg = MagneticConfig()
        cfg.particleCount = 128
        cfg.initialHeadingBiasSigmaDeg = 0
        cfg.headingBiasWalkDegPerM = 0
        cfg.initialScaleSigma = 0
        cfg.scaleWalkPerM = 0
        cfg.positionNoiseFloorCm = 0
        cfg.positionNoiseFraction = 0
        let loc = MagneticLocalizer(field: field, walkable: nil, config: cfg, seed: 5)
        loc.reset(start: Point2(1000, 1000), spreadCm: 0)
        let delta = Point2(0, 60)
        loc.step(delta: delta, feature: nil)
        let (_, oldSpread, _) = loc.weightedSpread()
        let before = loc.headingBiasesForTesting()
        let guess = WalkingDirectionMotion(sigmaRad: FusionMath.radians(100), stepCount: 1)
        loc.step(delta: delta, feature: nil, walkingDirection: guess)
        let (_, spread, _) = loc.weightedSpread()
        XCTAssertGreaterThan(spread, oldSpread + 25)
        XCTAssertEqual(loc.headingBiasesForTesting(), before)
    }
}
