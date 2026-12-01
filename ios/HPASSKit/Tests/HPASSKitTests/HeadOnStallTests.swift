import Foundation
import XCTest
@testable import HPASSKit

final class HeadOnStallTests: XCTestCase {
    private let junction = Point2(500, 437.5)

    private func geometry() -> WalkableMap {
        let polygon = [Point2(400, 100), Point2(600, 100), Point2(600, 350),
                       Point2(1100, 350), Point2(1100, 450), Point2(400, 450)]
        return WalkableMap(units: [MapUnit(id: "hall", category: "room", polygon: polygon)],
                           doors: [], walls: [MapRect(center: Point2(750, 475), width: 700,
                                                    thickness: 10, rotationDeg: 0)],
                           obstacles: [], widthCm: 1200, heightCm: 600)
    }

    private func localizer(_ map: WalkableMap, at start: Point2) -> MagneticLocalizer {
        let field = MagneticFieldMap(widthCm: 1200, heightCm: 600, cellCm: 50,
                                     cells: Array(repeating: nil, count: 24 * 12),
                                     sigmas: Array(repeating: nil, count: 24 * 12))
        var cfg = MagneticConfig()
        cfg.wallTangentMotion = true
        cfg.wallStallRecovery = true
        cfg.roomConstraints = true
        cfg.particleCount = 32
        cfg.initialHeadingBiasSigmaDeg = 0
        cfg.headingBiasWalkDegPerM = 0
        cfg.initialScaleSigma = 0
        cfg.scaleWalkPerM = 0
        cfg.positionNoiseFraction = 0
        cfg.positionNoiseFloorCm = 0
        let loc = MagneticLocalizer(field: field, walkable: map, config: cfg, seed: 5)
        loc.reset(start: start, spreadCm: 0)
        loc.captureWallHits = true
        return loc
    }

    private func engine(heading: Double, enabled: Bool = true, everySample: Bool = false) -> FusionEngine {
        let f = FusionEngine.live(corridors: [], start: .zero, headingRad: heading, compass: false,
                                  carryMotion: true, mapAreaM2: 72)
        // This synthetic fixture has no horizontal gait signal; it isolates #109.
        f.config.walkingDirectionPDR = false
        f.config.turnAwarePDR = enabled
        f.config.motion.internalClassifier = false
        if everySample { f.config.outputIntervalMs = 0 }
        return f
    }

    private func sample(_ i: Int, walkingFrom start: Int, gyro: Double) -> IMUSample {
        let gait = i >= start ? 3.2 * sin(Double(i - start) * 2 * .pi / 29) : 0
        return IMUSample(tMs: Int64(i) * 20, ax: 0, ay: 0, az: 9.80665 + gait,
                         gx: 0, gy: 0, gz: gyro, mx: 0, my: 0, mz: 0)
    }

    func testRelativeLiveProfileOnlyEnablesTurnAwarePDRForSmallMaps() {
        XCTAssertTrue(FusionConfig.live(hasCorridors: false, compass: false, mapAreaM2: 1000).turnAwarePDR)
        XCTAssertFalse(FusionConfig.live(hasCorridors: false, compass: false, mapAreaM2: 1001).turnAwarePDR)
        XCTAssertFalse(FusionConfig.live(hasCorridors: false, compass: true, mapAreaM2: 100).turnAwarePDR)
        XCTAssertFalse(FusionConfig().turnAwarePDR)
    }

    func testNinetyDegreeJunctionTurnFollowsNewCorridor() {
        let map = geometry()
        let loc = localizer(map, at: junction)
        let corrected = engine(heading: 0)
        let legacy = engine(heading: 0, enabled: false)
        corrected.setCarryMode(.swinging)
        legacy.setCarryMode(.swinging)
        var lastOdo = Point2.zero
        var lastReport = junction
        var checkedTurn = false
        for i in 0..<220 {
            let g = (50..<70).contains(i) ? Double.pi / 0.8 : 0
            let s = sample(i, walkingFrom: 74, gyro: g)
            let old = legacy.process(s)
            guard let out = corrected.process(s) else { continue }
            if i == 68 {
                checkedTurn = true
                XCTAssertGreaterThan(out.headingDeg, 65)
                XCTAssertLessThan(old?.headingDeg ?? 360, 45)
            }
            let e = loc.step(delta: out.position - lastOdo, feature: nil)
            lastOdo = out.position
            XCTAssertTrue(e.converged && map.wallMotionIsClear(from: lastReport, to: e.position))
            XCTAssertNotEqual(loc.lastWallMotion?.contact?.approach, .headOn)
            lastReport = e.position
        }
        XCTAssertTrue(checkedTurn)
        XCTAssertGreaterThan(lastReport.x - junction.x, 200)
        XCTAssertEqual(lastReport.y, junction.y, accuracy: 10)
    }

    func testCarryModeSwitchKeepsCourseInCorridor() {
        let map = geometry()
        let start = Point2(650, 410)
        let loc = localizer(map, at: start)
        let f = engine(heading: .pi / 2, everySample: true)
        f.setCarryMode(.texting)
        var last: FusionOutput?
        var lastOdo = Point2.zero
        var point = start
        for i in 0..<165 {
            // These external hints isolate the PDR source change, not a physical regrip.
            if i == 50 { f.setCarryMode(.swinging) }
            if i == 105 { f.setCarryMode(.texting) }
            let g = i >= 50 && i < 105 ? 0.45 * sin(Double(i - 50) * 2 * .pi / 28) : 0
            guard let out = f.process(sample(i, walkingFrom: 15, gyro: g)) else { continue }
            if let before = last {
                if i == 50 || i == 105 {
                    XCTAssertLessThan(abs(FusionMath.wrapPi(out.headingRad - before.headingRad)), 2 * .pi / 180)
                }
                // The product PF gets PDR differences at ~3 Hz, not every IMU sample.
                if i.isMultiple(of: 17) {
                    let e = loc.step(delta: out.position - lastOdo, feature: nil)
                    lastOdo = out.position
                    XCTAssertTrue(e.converged && map.wallMotionIsClear(from: point, to: e.position))
                    XCTAssertNotEqual(loc.lastWallMotion?.contact?.approach, .headOn)
                    point = e.position
                }
            }
            last = out
        }
        XCTAssertGreaterThan(point.x - start.x, 200)

        var heading = TurnAwarePDRHeading()
        heading.update(theta: 0, yawRate: 0, dt: 0.02, strideS: 0.6)
        heading.update(theta: 0.4, yawRate: 0, dt: 0.02, strideS: 0.6)
        let before = heading.angle ?? 0
        heading.update(theta: 0.4, yawRate: 0, dt: 0.02, strideS: nil)
        let after = heading.angle ?? 0
        XCTAssertGreaterThan(after, before)
        XCTAssertLessThanOrEqual(after - before, .pi / 100 + 1e-9)
    }

    func testActualHeadOnWalkStillCannotTunnel() {
        let map = geometry()
        let loc = localizer(map, at: junction)
        let f = engine(heading: 0)
        f.setCarryMode(.texting)
        var lastOdo = Point2.zero
        var lastReport = junction
        var headOn = 0
        for i in 0..<130 {
            guard let out = f.process(sample(i, walkingFrom: 20, gyro: 0)) else { continue }
            let e = loc.step(delta: out.position - lastOdo, feature: nil)
            lastOdo = out.position
            XCTAssertTrue(map.wallMotionIsClear(from: lastReport, to: e.position))
            XCTAssertLessThan(e.position.y, 450)
            if loc.lastWallMotion?.contact?.approach == .headOn {
                headOn += 1
                XCTAssertEqual(loc.lastWallMotion?.slideAttempted, false)
            }
            lastReport = e.position
        }
        XCTAssertGreaterThan(lastOdo.y, 100)
        XCTAssertGreaterThan(headOn, 0)
        XCTAssertLessThan(loc.particleMean.y, 450)
    }
}
