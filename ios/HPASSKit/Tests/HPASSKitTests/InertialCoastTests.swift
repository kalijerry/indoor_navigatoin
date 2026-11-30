import XCTest
@testable import HPASSKit

final class InertialCoastTests: XCTestCase {
    private func feature(_ x: Double) -> MagneticFeature {
        let v = -40 + x / 20
        let h = 24 + x / 35
        return MagneticFeature(total: (v * v + h * h).squareRoot(), vertical: v, horizontal: h)
    }

    private func room(hole: ClosedRange<Double> = 1000...2600) -> (MagneticFieldMap, WalkableMap) {
        let cells: [MagneticFeature?] = (0..<1440).map { i in
            let x = (Double(i % 120) + 0.5) * 50
            return hole.contains(x) ? nil : feature(x)
        }
        let sigma = MagneticFeature(total: 0.5, vertical: 0.5, horizontal: 0.5)
        let map = MagneticFieldMap(widthCm: 6000, heightCm: 600, cellCm: 50, cells: cells,
                                   sigmas: cells.map { $0 == nil ? nil : sigma })
        let walk = WalkableMap(floor: [[Point2(0, 100), Point2(6000, 100), Point2(6000, 500), Point2(0, 500)]],
                               obstacles: [], widthCm: 6000, heightCm: 600)
        return (map, walk)
    }

    private func fixedMotion() -> MagneticConfig {
        var c = MagneticConfig.tracking(odometry: .pdr)
        c.particleCount = 800
        c.initialHeadingBiasSigmaDeg = 0
        c.headingBiasWalkDegPerM = 0
        c.initialScaleSigma = 0
        c.scaleWalkPerM = 0
        c.positionNoiseFraction = 0
        c.convergedPositionNoiseFraction = 0
        c.positionNoiseFloorCm = 0
        c.hybridOffset = false
        c.magneticCorrelationCm = 0
        c.convergedMagWeight = 1
        c.observationSigmaFloorUT = 1
        c.wallSlide = true
        return c
    }

    func testCoastingProfileDoesNotInventAColdStartFix() {
        XCTAssertFalse(MagneticConfig().inertialCoast)
        XCTAssertTrue(MagneticConfig.tracking(odometry: .pdr).inertialCoast)
        let c = MagneticConfig.liveColdStart(visualOdometry: false, mapAreaM2: 360)
        XCTAssertTrue(c.inertialCoast)
        let (field, walkable) = room()
        let loc = MagneticLocalizer(field: field, walkable: walkable, config: c, seed: 7)
        loc.reset(start: nil)
        let estimate = loc.step(delta: Point2(25, 0), feature: nil)
        XCTAssertFalse(estimate.converged)
        XCTAssertFalse(estimate.inertialCoasting)
    }

    func testNarrowGapKeepsKnownStartTrackingUnchanged() {
        let (field, walkable) = room(hole: 1000...1100)
        let withCoast = fixedMotion()
        var withoutCoast = withCoast
        withoutCoast.inertialCoast = false
        let active = MagneticLocalizer(field: field, walkable: walkable, config: withCoast, seed: 7)
        let reference = MagneticLocalizer(field: field, walkable: walkable, config: withoutCoast, seed: 7)
        var truth = Point2(800, 300)
        for l in [active, reference] { l.reset(start: truth, spreadCm: 0) }
        var crossedGap = false
        for _ in 0..<24 {
            let delta = Point2(25, 0)
            truth = truth + delta
            let e = active.step(delta: delta, feature: feature(truth.x))
            let expected = reference.step(delta: delta, feature: feature(truth.x))
            crossedGap = crossedGap || field.sample(at: e.position) == nil
            XCTAssertFalse(e.inertialCoasting)
            XCTAssertEqual(e.updates, expected.updates)
            XCTAssertEqual(e.position, expected.position)
            XCTAssertEqual(e.converged, expected.converged)
        }
        XCTAssertTrue(crossedGap)
    }

    func testMappedParticleSupportPreventsCoastEvenIfReportIsInHole() {
        let (field, walkable) = room()
        var c = fixedMotion()
        c.resampleThreshold = 0
        let loc = MagneticLocalizer(field: field, walkable: walkable, config: c, seed: 7)
        loc.reset(start: Point2(1300, 300), spreadCm: 0)
        loc.moveParticlesForTesting(fraction: 0.2, to: Point2(2800, 300), spreadCm: 0)
        var e = loc.estimate()
        for _ in 0..<24 {
            let prior = e.updates
            e = loc.step(delta: Point2(50, 0), feature: feature(2800))
            XCTAssertNil(field.sample(at: e.position))
            XCTAssertFalse(e.inertialCoasting)
            XCTAssertEqual(e.updates, prior + 1)
        }
    }

    func testTenMetersWithoutCoverageKeepsTrackingAndSlidesAlongWall() {
        let (field, walkable) = room()
        var c = fixedMotion()
        c.lostConfidence = 0.99
        c.lostUpdates = 1
        let loc = MagneticLocalizer(field: field, walkable: walkable, config: c, seed: 7)
        loc.reset(start: Point2(800, 300), spreadCm: 0)
        var e = loc.step(delta: Point2(250, 0), feature: nil)
        XCTAssertFalse(e.inertialCoasting, "跨过覆盖边界的整步不算已在空洞里走过")
        for _ in 0..<8 { e = loc.step(delta: Point2(25, 0), feature: nil) }
        XCTAssertTrue(e.inertialCoasting)
        let entry = e
        let misleading = feature(4400) // 有读数，但不是可用于此处定位的地图观测
        for _ in 0..<48 {
            let previous = e
            e = loc.step(delta: Point2(25, 0), feature: misleading)
            XCTAssertTrue(e.converged)
            XCTAssertTrue(e.inertialCoasting)
            XCTAssertLessThan(e.position.distance(to: previous.position), 300)
            XCTAssertEqual(e.updates, entry.updates)
        }
        XCTAssertGreaterThan(e.position.distance(to: entry.position), 1000)
        XCTAssertGreaterThan(e.confidence, 0)
        XCTAssertLessThan(e.confidence, entry.confidence)
        XCTAssertGreaterThanOrEqual(e.uncertaintyCm, 180)
        let previous = e.position
        e = loc.step(delta: Point2(25, 225), feature: misleading)
        XCTAssertTrue(walkable.isSegmentClear(from: previous, to: e.position))
        XCTAssertEqual(e.position.x, previous.x + 25, accuracy: 0.001)
        XCTAssertEqual(e.position.y, previous.y, accuracy: 0.001)
        XCTAssertEqual(loc.lostCount, 0)
        XCTAssertEqual(loc.globalFallbackCount, 0)
        var classifier = FixQualityClassifier()
        let fix = LocalizationFix.from(e, timestampMs: 0, pdrHeadingRad: nil, classifier: &classifier)
        XCTAssertEqual(fix.quality, .degraded)
    }

    func testCoastingUsesRegainedMagneticSupportWithoutFarSnap() {
        let (field, walkable) = room()
        let loc = MagneticLocalizer(field: field, walkable: walkable, config: fixedMotion(), seed: 7)
        loc.reset(start: Point2(1300, 300), spreadCm: 0)
        var e = loc.estimate()
        for _ in 0..<10 { e = loc.step(delta: Point2(25, 0), feature: nil) }
        XCTAssertTrue(e.inertialCoasting)
        let entry = e
        loc.moveParticlesForTesting(fraction: 0.2, to: Point2(3000, 300), spreadCm: 0)
        for _ in 0..<4 {
            e = loc.step(delta: Point2(25, 0), feature: feature(3000))
            XCTAssertTrue(e.inertialCoasting, "远处有图不等于本地重锚")
        }
        XCTAssertGreaterThan(e.updates, entry.updates)
        XCTAssertEqual(e.position.x, entry.position.x + 100, accuracy: 0.001)
    }

    func testFreshLocalCoverageReanchorsWithoutTeleport() throws {
        let (field, walkable) = room()
        let loc = MagneticLocalizer(field: field, walkable: walkable, config: fixedMotion(), seed: 11)
        var truth = Point2(800, 300)
        loc.reset(start: truth, spreadCm: 55)
        var e = loc.estimate()
        while truth.x < 2700 {
            truth = truth + Point2(25, 0)
            let previous = e.position
            e = loc.step(delta: Point2(26, 0), feature: nil)
            XCTAssertTrue(e.converged)
            XCTAssertLessThan(e.position.distance(to: previous), 300)
        }
        XCTAssertTrue(e.inertialCoasting)
        XCTAssertNotNil(field.sample(at: e.position))
        for _ in 0..<6 {
            truth = truth + Point2(25, 0)
            e = loc.step(delta: Point2(26, 0), feature: feature(truth.x), magneticReadingFresh: false)
            XCTAssertTrue(e.inertialCoasting, "旧读数不能结束续航")
        }
        let coastError = e.position.distance(to: truth)
        var reanchored: MagneticEstimate?
        for _ in 0..<40 {
            truth = truth + Point2(25, 0)
            let previous = e.position
            e = loc.step(delta: Point2(26, 0), feature: feature(truth.x))
            XCTAssertTrue(e.converged)
            XCTAssertLessThan(e.position.distance(to: previous), 300)
            if !e.inertialCoasting {
                reanchored = e
                break
            }
        }
        let recovered = try XCTUnwrap(reanchored)
        XCTAssertLessThan(recovered.position.distance(to: truth), coastError)
        XCTAssertLessThan(recovered.position.distance(to: truth), 65)
        XCTAssertEqual(loc.lostCount, 0)
        XCTAssertEqual(loc.globalFallbackCount, 0)
    }

    func testLongCoastCanReanchorTwoMetersAwayOnSecondFreshUpdate() {
        let (field, walkable) = room()
        let loc = MagneticLocalizer(field: field, walkable: walkable, config: fixedMotion(), seed: 7)
        loc.reset(start: Point2(1200, 300), spreadCm: 0)
        var e = loc.estimate()
        for _ in 0..<16 { e = loc.step(delta: Point2(100, 0), feature: nil) }
        XCTAssertTrue(e.inertialCoasting)
        XCTAssertEqual(e.position.x, 2800, accuracy: 0.001)
        loc.moveParticlesForTesting(fraction: 1, to: Point2(3000, 300), spreadCm: 0)
        e = loc.step(delta: Point2(50, 0), feature: feature(3050))
        XCTAssertTrue(e.inertialCoasting)
        XCTAssertEqual(e.position.x, 2850, accuracy: 0.001)
        e = loc.step(delta: Point2(50, 0), feature: feature(3100))
        XCTAssertFalse(e.inertialCoasting)
        XCTAssertEqual(e.position.x, 3100, accuracy: 0.001)
    }

    func testExplicitWrongLockCanBreakCoast() {
        let (field, walkable) = room()
        let loc = MagneticLocalizer(field: field, walkable: walkable, config: fixedMotion(), seed: 11)
        loc.reset(start: Point2(1600, 300), spreadCm: 0)
        XCTAssertFalse(loc.step(delta: .zero, feature: nil).inertialCoasting)
        for _ in 0..<10 { loc.step(delta: Point2(25, 0), feature: nil) }
        XCTAssertTrue(loc.estimate().inertialCoasting)
        loc.declareLost()
        XCTAssertFalse(loc.estimate().inertialCoasting)
        XCTAssertFalse(loc.isConverged)
        XCTAssertNil(loc.localRecoveryCenter)
    }
}
