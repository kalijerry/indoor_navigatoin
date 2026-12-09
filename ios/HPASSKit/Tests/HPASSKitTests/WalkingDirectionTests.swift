import Foundation
import XCTest
@testable import HPASSKit

final class WalkingDirectionTests: XCTestCase {
    private enum Scenario: Equatable {
        case rotatePhone, sideways, turnBody, sway, ambiguous, smallTurn, lateralTurn
    }

    private func run(_ scenario: Scenario, enabled: Bool = true) -> [FusionOutput] {
        simulate(scenario, enabled: enabled).rows
    }

    private func simulate(_ scenario: Scenario, enabled: Bool = true) -> (rows: [FusionOutput], diagnostics: WalkingDirectionDiagnostics) {
        var cfg = FusionConfig.live(hasCorridors: false, compass: false, carryMotion: true, mapAreaM2: 500)
        cfg.walkingDirectionPDR = enabled
        cfg.gaitDirectionPDR = false  // 这里比较混合估计和 #109 本身；步态方向另见 GaitDirectionTests
        cfg.outputIntervalMs = 0
        cfg.motion.internalClassifier = false
        cfg.motion.adaptiveStepDetection = false
        let engine = FusionEngine(corridors: [], config: cfg)
        // The coordinate frame is seeded with phone yaw, not the walking direction.
        engine.setInitialPosition(.zero, headingRad: scenario == .sideways ? Double.pi / 2 : 0)

        var out: [FusionOutput] = []
        for i in 0...650 {
            let t = Double(i) * 0.02
            let turnDuration: Double = scenario == .smallTurn ? 0.25 : 0.8
            let turnAngle = scenario == .smallTurn ? FusionMath.radians(30) : Double.pi / 2
            let turnProgress = min(max((t - 5.2) / turnDuration, 0.0), 1.0)
            let turn = turnAngle * turnProgress
            var turnRate = (5.2...(5.2 + turnDuration)).contains(t) ? turnAngle / turnDuration : 0.0
            let body = scenario == .turnBody ? turn : 0
            var phone = scenario == .sideways ? Double.pi / 2 : turn
            if scenario == .sway {
                let frequency = 2 * Double.pi / 0.9
                let amplitude = FusionMath.radians(10)
                phone = amplitude * sin(frequency * t)
                turnRate = i == 0 ? 0 : (phone - amplitude * sin(frequency * (t - 0.02))) / 0.02
            }
            let phase = 2 * Double.pi * t / 0.60
            let forwardAccel = (scenario == .ambiguous ? -0.03 : -1.6) * sin(phase)
            let inward = scenario == .turnBody || scenario == .lateralTurn ? 1.1 * turnRate : 0
            let worldX = -sin(body) * forwardAccel - cos(body) * inward
            let worldY = cos(body) * forwardAccel - sin(body) * inward
            let worldZ = FusionMath.gravity + 2.5 * cos(phase)
            let ax = cos(phone) * worldX + sin(phone) * worldY
            let ay = -sin(phone) * worldX + cos(phone) * worldY
            // Additional constant pitch in the sideways condition.
            let pitch = scenario == .sideways ? Double.pi / 5 : 0.0
            let gyro = scenario == .sideways ? 0 : turnRate
            let sample = IMUSample(tMs: Int64(i * 20), ax: ax,
                                   ay: cos(pitch) * ay + sin(pitch) * worldZ,
                                   az: -sin(pitch) * ay + cos(pitch) * worldZ,
                                   gx: 0, gy: sin(pitch) * gyro, gz: cos(pitch) * gyro,
                                   mx: 0, my: 0, mz: 0,
                                   gravity: (0, sin(pitch) * FusionMath.gravity, cos(pitch) * FusionMath.gravity))
            if let row = engine.process(sample) { out.append(row) }
        }
        return (out, engine.walkingDirectionDiagnostics)
    }

    private func displacement(_ rows: [FusionOutput], after ms: Int64, minimumSteps: Int = 7) throws -> Point2 {
        let start = try XCTUnwrap(rows.first { $0.tMs >= ms })
        let end = try XCTUnwrap(rows.last)
        XCTAssertGreaterThanOrEqual(end.stepCount - start.stepCount, minimumSteps)
        return end.position - start.position
    }

    func testStraightWalkDoesNotFollowNinetyDegreePhoneRotation() throws {
        let (filtered, diagnostics) = simulate(.rotatePhone)
        let d = try displacement(filtered, after: 4_500)
        XCTAssertGreaterThan(d.y, 450)
        let legacy = run(.rotatePhone, enabled: false)
        let old = try displacement(legacy, after: 4_500)
        XCTAssertGreaterThan(old.x, 750)
        XCTAssertLessThan(abs(d.x), old.x / 2)  // no retroactive trajectory rewrite
        let recovered = try displacement(filtered, after: 9_200, minimumSteps: 4)
        XCTAssertGreaterThan(recovered.y, 350)
        XCTAssertLessThan(abs(recovered.x), 25)
        XCTAssertEqual(diagnostics.phoneOnlyRotations, 1)
        XCTAssertEqual(diagnostics.totalOffsetChangeDeg, 90, accuracy: 5)
        XCTAssertEqual(diagnostics.ambiguityWidenings, 0)
        XCTAssertEqual(diagnostics.meanPCANudgeDeg, 0)
        XCTAssertNil(legacy.last?.walkingDirection)
    }

    func testUnlabelledSidewaysStartDoesNotChooseAPCADirection() throws {
        // At 90° from the phone yaw the two signs of the same PCA axis are
        // equally plausible. Without a carry/map prior, do not pick one.
        let rows = run(.sideways)
        let d = try displacement(rows, after: 3_000)
        XCTAssertGreaterThan(d.x, 550)
        XCTAssertLessThan(abs(d.y), 30)
        let motion = try XCTUnwrap(rows.last?.walkingDirection)
        XCTAssertLessThan(motion.sigmaRad, FusionMath.radians(20))
    }

    func testRealBodyTurnChangesTravelDirection() throws {
        let rows = run(.turnBody)
        let d = try displacement(rows, after: 7_500)
        XCTAssertGreaterThan(d.x, 350)
        XCTAssertLessThan(abs(d.y), 80)
    }

    func testNaturalHandSwayDoesNotAccumulateOffset() throws {
        let rows = run(.sway)
        let d = try displacement(rows, after: 3_000)
        let old = try displacement(run(.sway, enabled: false), after: 3_000)
        XCTAssertGreaterThan(d.y, 900)
        XCTAssertLessThan(abs(d.x), 10)
        XCTAssertLessThan(abs(d.x - old.x), 8)
        XCTAssertTrue(rows.allSatisfy { $0.walkingDirection?.sigmaRad == 0 })
    }

    func testUnconfirmedGesturesMatch109Exactly() {
        for scenario in [Scenario.sway, .smallTurn, .ambiguous, .turnBody, .lateralTurn] {
            let (rows, stats) = simulate(scenario)
            let old = run(scenario, enabled: false)
            XCTAssertFalse(rows.isEmpty)
            XCTAssertEqual(rows.map(\.headingRad), old.map(\.headingRad))
            XCTAssertEqual(rows.map(\.position), old.map(\.position))
            XCTAssertEqual(rows.map(\.uncertaintyCm), old.map(\.uncertaintyCm))
            XCTAssertTrue(rows.allSatisfy { $0.walkingDirection?.sigmaRad == 0 })
            XCTAssertEqual(stats, WalkingDirectionDiagnostics())
        }
    }

    func testCallingKeepsMultipleCarryHypothesesInTheParticles() throws {
        var cfg = FusionConfig.live(hasCorridors: false, compass: false, carryMotion: true, mapAreaM2: 500)
        cfg.walkingDirectionPDR = true
        cfg.motion.internalClassifier = false
        cfg.outputIntervalMs = 0
        let engine = FusionEngine(corridors: [], config: cfg)
        engine.setInitialPosition(.zero, headingRad: 0)
        engine.setCarryMode(.calling)
        let sample = IMUSample(tMs: 20, ax: 0, ay: 0, az: FusionMath.gravity,
                               gx: 0, gy: 0, gz: 0, mx: 0, my: 0, mz: 0)
        let prior = try XCTUnwrap(engine.process(sample)?.walkingDirection?.prior)
        XCTAssertEqual(prior.residual(quantile: 0.1, normal: 0), Double.pi / 2, accuracy: 1e-9)
        XCTAssertEqual(prior.residual(quantile: 0.5, normal: 0), -Double.pi / 2, accuracy: 1e-9)
        XCTAssertEqual(abs(prior.residual(quantile: 0.9, normal: 0)), Double.pi, accuracy: 1e-9)
    }

    func testLiveProfileKeeps109ButDoesNotEnableHybridByDefault() {
        let smallMap = FusionConfig.live(hasCorridors: false, compass: false, mapAreaM2: 1000)
        XCTAssertTrue(smallMap.turnAwarePDR)
        XCTAssertFalse(smallMap.walkingDirectionPDR)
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
