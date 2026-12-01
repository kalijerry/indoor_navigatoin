import XCTest
@testable import HPASSKit

final class InertialCoastTests: XCTestCase {
    private func feature(_ x: Double) -> MagneticFeature {
        let v = -40 + x / 20
        let h = 24 + x / 35
        return MagneticFeature(total: (v * v + h * h).squareRoot(), vertical: v, horizontal: h)
    }

    private func floor(_ left: Double = 0, _ right: Double = 6000) -> [Point2] {
        [Point2(left, 100), Point2(right, 100), Point2(right, 500), Point2(left, 500)]
    }

    private func room(hole: ClosedRange<Double> = 1000...2600, category: String = "kitchen",
                      openEntry: Bool = true,
                      magneticFeature: ((Point2) -> MagneticFeature)? = nil) -> (MagneticFieldMap, WalkableMap) {
        let cells: [MagneticFeature?] = (0..<1440).map { i in
            let x = (Double(i % 120) + 0.5) * 50
            let y = (Double(i / 120) + 0.5) * 50
            return hole.contains(x) ? nil : (magneticFeature?(Point2(x, y)) ?? feature(x))
        }
        let sigma = MagneticFeature(total: 0.5, vertical: 0.5, horizontal: 0.5)
        let map = MagneticFieldMap(widthCm: 6000, heightCm: 600, cellCm: 50, cells: cells,
                                   sigmas: cells.map { $0 == nil ? nil : sigma })
        let units = [MapUnit(id: "west", category: "walkway", polygon: floor(0, 1000)),
                     MapUnit(id: "hole", category: category, polygon: floor(1000, 2600)),
                     MapUnit(id: "east", category: "walkway", polygon: floor(2600, 6000))]
        let doors = (openEntry ? [1000.0, 2600.0] : [2600.0]).map {
            MapRect(center: Point2($0, 300), width: 400, thickness: 10, rotationDeg: 90)
        }
        let walk = WalkableMap(units: units, doors: doors, walls: [], obstacles: [], widthCm: 6000, heightCm: 600)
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
        c.roomConstraints = true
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

    func testGapsOutsideUnsurveyedRoomsLeaveTrackingUnchanged() throws {
        let (field, _) = room()
        let noRoomGraph = WalkableMap(floor: [floor()], obstacles: [], widthCm: 6000, heightCm: 600)
        var legacy = StoreMap(width: 6000, height: 600, shelves: [], crosses: [],
                              others: [(shapeType: "MapDoor", x: 1000, y: 300, width: 400, height: 10, rotation: 90)])
        legacy.floor = [floor(0, 1000), floor(1000, 2600), floor(2600, 6000)]
        let fallbackRoomGraph = try XCTUnwrap(WalkableMap(roomsOf: legacy))
        let (corridorField, corridorGap) = room(category: "walkway")
        let (partialField, partiallyMappedRoom) = room(hole: 1100...2600)
        let (narrowField, narrowGap) = room(hole: 1000...1100)
        let fixtures = [(field, noRoomGraph, "no room graph"), (field, fallbackRoomGraph, "legacy floor labels"),
                        (corridorField, corridorGap, "walkway unit"), (partialField, partiallyMappedRoom, "6.25% covered"),
                        (narrowField, narrowGap, "narrow gap in a mapped room")]
        let withCoast = fixedMotion()
        var withoutCoast = withCoast
        withoutCoast.inertialCoast = false
        for (mag, walkable, name) in fixtures {
            let active = MagneticLocalizer(field: mag, walkable: walkable, config: withCoast, seed: 7)
            let reference = MagneticLocalizer(field: mag, walkable: walkable, config: withoutCoast, seed: 7)
            var truth = Point2(800, 300)
            for l in [active, reference] { l.reset(start: truth, spreadCm: 0) }
            var crossedGap = false
            for _ in 0..<40 {
                let delta = Point2(25, 0)
                truth = truth + delta
                let e = active.step(delta: delta, feature: feature(truth.x))
                let expected = reference.step(delta: delta, feature: feature(truth.x))
                crossedGap = crossedGap || mag.sample(at: e.position) == nil
                XCTAssertFalse(e.inertialCoasting, name)
                XCTAssertEqual(e.updates, expected.updates, name)
                XCTAssertEqual(e.position, expected.position, name)
                XCTAssertEqual(e.converged, expected.converged, name)
                XCTAssertEqual(e.confidence, expected.confidence, name)
                XCTAssertEqual(e.uncertaintyCm, expected.uncertaintyCm, name)
            }
            XCTAssertTrue(crossedGap, name)
        }
    }

    func testNearlyEmptyRoomStartsCoastingWithMappedParticleTail() {
        let (field, walkable) = room(hole: 1050...2600, category: "room") // one of 32 native columns mapped
        var c = fixedMotion()
        c.resampleThreshold = 0
        let loc = MagneticLocalizer(field: field, walkable: walkable, config: c, seed: 7)
        loc.reset(start: Point2(1300, 300), spreadCm: 0)
        loc.moveParticlesForTesting(fraction: 0.2, to: Point2(2800, 300), spreadCm: 0)
        let e = loc.step(delta: Point2(25, 0), feature: feature(2800))
        XCTAssertNil(field.sample(at: e.position))
        XCTAssertTrue(e.inertialCoasting)
        XCTAssertEqual(e.updates, 0)
    }

    func testClosedBoundaryDoesNotEnterUnsurveyedRoom() {
        let (field, walkable) = room(openEntry: false)
        let loc = MagneticLocalizer(field: field, walkable: walkable, config: fixedMotion(), seed: 7)
        loc.reset(start: Point2(900, 300), spreadCm: 0)
        let e = loc.step(delta: Point2(250, 0), feature: nil)
        XCTAssertFalse(e.inertialCoasting)
        XCTAssertEqual(e.position.x, 900, accuracy: 0.001)
    }

    func testTenMetersWithoutCoverageKeepsTrackingAndSlidesAlongWall() {
        let (field, walkable) = room()
        var c = fixedMotion()
        c.lostConfidence = 0.99
        c.lostUpdates = 1
        let loc = MagneticLocalizer(field: field, walkable: walkable, config: c, seed: 7)
        loc.reset(start: Point2(800, 300), spreadCm: 0)
        var e = loc.step(delta: Point2(250, 0), feature: nil)
        XCTAssertTrue(e.inertialCoasting, "按房间入口判断，不再等待走满 2 m")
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

    func testCoveredReturnHandsOffWithOneMeterLateralDrift() throws {
        let (field, walkable) = room(magneticFeature: { p in
            let v = -50 + (p.y - 300) / 10
            return MagneticFeature(total: (v * v + 576).squareRoot(), vertical: v, horizontal: 24)
        })
        var c = fixedMotion()
        c.sustainedClusterEvidence = true
        c.wallTangentMotion = true
        c.resampleThreshold = 0
        c.lostConfidence = 0.1
        let loc = MagneticLocalizer(field: field, walkable: walkable, config: c, seed: 7)
        loc.reset(start: Point2(2800, 300), spreadCm: 0)
        var e = loc.estimate()
        for _ in 0..<16 { e = loc.step(delta: Point2(-25, 0), feature: nil) }
        XCTAssertTrue(e.inertialCoasting)
        // True path stays at y=300; insert a 1 m lateral odometry error inside the room.
        for _ in 0..<4 { e = loc.step(delta: Point2(0, 25), feature: nil) }
        for _ in 0..<8 { e = loc.step(delta: Point2(25, 0), feature: nil) }
        XCTAssertTrue(e.inertialCoasting)
        let coveredStart = e.position
        XCTAssertEqual(coveredStart.y, 400, accuracy: 0.001)
        let reading = try XCTUnwrap(field.sample(at: Point2(coveredStart.x, 300))).mean
        // A magnetically indistinguishable remote hypothesis keeps the local mass below
        // the old 60% gate; ordinary tracking can still correct the nearby posterior.
        loc.setParticleCloudForTesting { i in
            if i < 200 { return Point2(coveredStart.x, 300) }
            if i < 400 { return coveredStart }
            return Point2(coveredStart.x + 700, 300)
        }
        for i in 1...4 {
            let previous = e.position
            e = loc.step(delta: Point2(26, 0), feature: reading)
            XCTAssertEqual(e.inertialCoasting, i < 4)
            XCTAssertEqual(e.position.y, coveredStart.y, accuracy: 0.001, "coverage alone must not move the dot")
            XCTAssertTrue(walkable.wallMotionIsClear(from: previous, to: e.position))
        }
        XCTAssertNil(e.positionChange, "coverage handoff is not a relocation")
        XCTAssertEqual(e.position.x - coveredStart.x, 104, accuracy: 0.001)
        let handoffUpdates = e.updates
        for _ in 0..<4 {
            let previous = e.position
            e = loc.step(delta: Point2(25, 0), feature: reading)
            XCTAssertTrue(e.converged)
            XCTAssertFalse(e.inertialCoasting)
            XCTAssertTrue(walkable.wallMotionIsClear(from: previous, to: e.position))
            XCTAssertLessThan(e.position.distance(to: previous), 150)
        }
        XCTAssertGreaterThan(e.updates, handoffUpdates)
        XCTAssertLessThan(abs(e.position.y - 300), 50)
        XCTAssertEqual(loc.lostCount, 0)
    }

    func testCoveredReportCanResumeBeforeParticlesHaveAnyMapSupport() throws {
        let (field, walkable) = room()
        let loc = MagneticLocalizer(field: field, walkable: walkable, config: fixedMotion(), seed: 7)
        loc.reset(start: Point2(2400, 300), spreadCm: 0)
        var e = loc.estimate()
        for _ in 0..<8 { e = loc.step(delta: Point2(25, 0), feature: nil) }
        XCTAssertTrue(e.inertialCoasting)
        let start = e.position
        XCTAssertNotNil(field.sample(at: start))
        loc.setParticleCloudForTesting { _ in Point2(1400, 300) }
        for i in 1...6 {
            let p = start + Point2(Double(i) * 26, 0)
            let reading = try XCTUnwrap(field.sample(at: p)).mean
            e = loc.step(delta: Point2(26, 0), feature: reading)
            XCTAssertEqual(e.inertialCoasting, i < 4)
            XCTAssertEqual(e.position.x, p.x, accuracy: 0.001)
            if i <= 4 { XCTAssertEqual(e.updates, 0, "no mapped particle has contributed yet") }
        }
        XCTAssertGreaterThan(e.updates, 0, "normal observation updates have resumed")
    }

    func testWithoutFreshReadingsCoastIsBoundedOutsideRoom() {
        let (field, walkable) = room()
        let loc = MagneticLocalizer(field: field, walkable: walkable, config: fixedMotion(), seed: 7)
        loc.reset(start: Point2(2401, 300), spreadCm: 0)
        var e = loc.estimate()
        for _ in 0..<7 { e = loc.step(delta: Point2(25, 0), feature: nil) }
        XCTAssertTrue(e.inertialCoasting)
        for i in 1...20 {
            e = loc.step(delta: Point2(25, 0), feature: feature(e.position.x + 25), magneticReadingFresh: false)
            XCTAssertEqual(e.inertialCoasting, i < 20)
        }
        XCTAssertEqual(e.position.x, 3076, accuracy: 0.001)
        XCTAssertEqual(e.updates, 0)
        XCTAssertNil(e.positionChange)
    }

    func testCoastTotalDistanceLimitDoesNotImmediatelyReenterSameRoom() {
        let (field, walkable) = room()
        let loc = MagneticLocalizer(field: field, walkable: walkable, config: fixedMotion(), seed: 7)
        loc.reset(start: Point2(1500, 300), spreadCm: 0)
        var e = loc.estimate()
        for i in 0..<32 {
            e = loc.step(delta: Point2(i.isMultiple(of: 2) ? 100 : -100, 0), feature: nil)
            XCTAssertEqual(e.inertialCoasting, i < 29)
        }
        XCTAssertEqual(e.position.x, 1500, accuracy: 0.001)
        XCTAssertTrue(e.converged)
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
