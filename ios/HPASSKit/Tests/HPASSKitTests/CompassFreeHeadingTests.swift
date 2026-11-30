import XCTest
@testable import HPASSKit

final class CompassFreeHeadingTests: XCTestCase {
    private func rect(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> [Point2] {
        [Point2(x0, y0), Point2(x1, y0), Point2(x1, y1), Point2(x0, y1)]
    }

    private func localizer(_ walk: WalkableMap, enabled: Bool) -> MagneticLocalizer {
        let field = MagneticFieldMap(widthCm: 1600, heightCm: 1400, cellCm: 50,
                                    cells: Array(repeating: nil, count: 32 * 28),
                                    sigmas: Array(repeating: nil, count: 32 * 28))
        var c = MagneticConfig()
        c.compassFreeHeading = enabled
        c.roomConstraints = true
        c.initialHeadingBiasSigmaDeg = 0
        c.headingBiasWalkDegPerM = 0
        c.initialScaleSigma = 0
        c.scaleWalkPerM = 0
        c.positionNoiseFraction = 0
        c.positionNoiseFloorCm = 0
        return MagneticLocalizer(field: field, walkable: walk, config: c, seed: 19)
    }

    func testConstantCompassOffsetAndDriftCorrectedWithinSevenMetresWithoutWallStall() throws {
        // 3.4 m between faces. Start away from the wall toward which the 32° offset points.
        let walk = WalkableMap(units: [MapUnit(id: "hall", polygon: rect(0, 95, 1600, 445))],
                               doors: [], walls: [
                                MapRect(center: Point2(800, 95), width: 1600, thickness: 10, rotationDeg: 0),
                                MapRect(center: Point2(800, 445), width: 1600, thickness: 10, rotationDeg: 0),
                               ], obstacles: [], widthCm: 1600, heightCm: 1400)
        let baseline = localizer(walk, enabled: false)
        let corrected = localizer(walk, enabled: true)
        baseline.captureWallHits = true
        corrected.captureWallHits = true
        let start = Point2(300, 390)
        baseline.reset(start: start, spreadCm: 0)
        corrected.reset(start: start, spreadCm: 0)
        var previous = start
        var oldPrevious = start
        var oldBlocked = 0
        var baselineWallHits = 0
        var h = 0.0
        var e = corrected.estimate()
        for i in 0..<28 {
            h = (90 + 32 + Double(i) * 0.2) * .pi / 180 // 0.8°/m of relative drift
            let d = Point2(25 * sin(h), 25 * cos(h))
            e = corrected.step(delta: d, feature: nil)
            XCTAssertEqual(corrected.lastWallHits?.hits, 0)
            XCTAssertEqual(corrected.lastWallHits?.trials, corrected.config.particleCount)
            XCTAssertGreaterThan(e.position.distance(to: previous), 24) // no blocked/shortened steps
            XCTAssertTrue(walk.isSegmentClear(from: previous, to: e.position))
            previous = e.position
            let old = baseline.step(delta: d, feature: nil).position
            baselineWallHits += try XCTUnwrap(baseline.lastWallHits?.hits)
            if old.distance(to: oldPrevious) < 1 { oldBlocked += 1 }
            oldPrevious = old
        }
        let heading = try XCTUnwrap(e.correctedHeading(pdrHeadingRad: h))
        XCTAssertEqual(heading * 180 / .pi, 90, accuracy: 5)
        XCTAssertGreaterThan(e.position.x - start.x, 630)
        XCTAssertGreaterThan(oldBlocked, 0)
        XCTAssertGreaterThan(baselineWallHits, 0)
        corrected.step(delta: .zero, feature: nil)
        XCTAssertNil(corrected.lastWallHits, "静止拍不能重复累加上一拍的触墙次数")
        XCTAssertEqual(try XCTUnwrap(baseline.estimate().headingBiasRad), 0, accuracy: 1e-7)
    }

    func testOpenRoomDiagonalRemainsDiagonal() throws {
        let perimeter = [100.0, 1300.0].flatMap { p in [
            MapRect(center: Point2(700, p), width: 1200, thickness: 10, rotationDeg: 0),
            MapRect(center: Point2(p, 700), width: 1200, thickness: 10, rotationDeg: 90),
        ] }
        let walk = WalkableMap(units: [MapUnit(id: "room", polygon: rect(100, 100, 1300, 1300))],
                               doors: [], walls: perimeter, obstacles: [], widthCm: 1600, heightCm: 1400)
        let loc = localizer(walk, enabled: true)
        let start = Point2(350, 350)
        loc.reset(start: start, spreadCm: 0)
        var e = loc.estimate()
        for _ in 0..<25 { e = loc.step(delta: Point2(20, 20), feature: nil) }
        XCTAssertLessThan(e.position.distance(to: Point2(850, 850)), 1e-7)
        XCTAssertEqual(try XCTUnwrap(e.correctedHeading(pdrHeadingRad: .pi / 4)), .pi / 4, accuracy: 1e-7)
    }

    func testExplicitRelativeSeedDoesNotReadMagneticHeading() throws {
        let relative = FusionEngine.live(corridors: [], start: .zero, headingRad: 0, compass: false)
        let legacy = FusionEngine.live(corridors: [], start: .zero, headingRad: nil, compass: true)
        var relativeOut: FusionOutput?, legacyOut: FusionOutput?
        for i in 0..<55 {
            let sample = IMUSample(tMs: Int64(i * 20), ax: 0, ay: 0, az: 9.80665,
                                   gx: 0, gy: 0, gz: 0, mx: 40, my: 0, mz: -25)
            relativeOut = relative.process(sample) ?? relativeOut
            legacyOut = legacy.process(sample) ?? legacyOut
        }
        XCTAssertEqual(try XCTUnwrap(relativeOut?.headingDeg), 0, accuracy: 1e-7)
        XCTAssertGreaterThan(abs(try XCTUnwrap(legacyOut?.headingDeg)), 45)
    }

    func testStraightGateDropsImmediatelyOnTurnAndIgnoresLargeCatchup() {
        var m = StraightHeadingMotion()
        XCTAssertFalse(m.observe(Point2(100, 0), distance: 100))
        XCTAssertTrue(m.observe(Point2(100, 0), distance: 100))
        XCTAssertFalse(m.observe(Point2(0, 40), distance: 40))
        XCTAssertFalse(m.observe(Point2(0, 300), distance: 300))
        XCTAssertFalse(m.observe(Point2(0, 60), distance: 60))
    }
}
