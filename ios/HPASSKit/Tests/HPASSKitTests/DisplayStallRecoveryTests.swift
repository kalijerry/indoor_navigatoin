import XCTest
@testable import HPASSKit

final class DisplayStallRecoveryTests: XCTestCase {
    private let report = Point2(750, 455)

    private func roomMap(open: Bool, obstructed: Bool = false) -> WalkableMap {
        let center = Point2(750, 400)
        let units = [
            MapUnit(id: "hall", category: "room",
                    polygon: [Point2(0, 400), Point2(1500, 400), Point2(1500, 800), Point2(0, 800)]),
            MapUnit(id: "R3", category: "room",
                    polygon: [Point2(0, 0), Point2(1500, 0), Point2(1500, 400), Point2(0, 400)])
        ]
        return WalkableMap(units: units,
                           doors: open ? [MapRect(center: center, width: 100, thickness: 12, rotationDeg: 0)] : [],
                           walls: [MapRect(center: center, width: 1400, thickness: 10, rotationDeg: 0)],
                           obstacles: obstructed ? [ShelfRect(code: "fixture", x: 750, y: 400,
                               width: 100, height: 24, rotation: 0)] : [], widthCm: 1500, heightCm: 800)
    }

    private func posterior(_ particles: [(Point2, Double)], open: Bool = true)
        -> DisplayStallRecovery.Posterior {
        let map = roomMap(open: open)
        return DisplayStallRecovery.posterior(around: report, particles: particles,
            contains: { map.isWalkable($0) }, clear: { map.wallMotionIsClear(from: $0, to: $1) },
            minimumLocalMass: 0.12)
    }

    func testDoorCorrectionNeedsContinuousRejectionExhaustionAndWalking() {
        var stall = DisplayStallRecovery()
        for _ in 0..<2 {
            XCTAssertFalse(stall.observe(at: report, walkedCm: 60, rejected: true, exhausted: true))
        }
        // Idle samples don't advance the walking timeout.
        for _ in 0..<10 {
            XCTAssertFalse(stall.observe(at: report, walkedCm: 0, rejected: true, exhausted: true))
        }
        XCTAssertFalse(stall.observe(at: report, walkedCm: 60, rejected: false, exhausted: true))
        for _ in 0..<2 {
            XCTAssertFalse(stall.observe(at: report, walkedCm: 60, rejected: true, exhausted: true))
        }
        XCTAssertFalse(stall.observe(at: report, walkedCm: 60, rejected: true, exhausted: false))
        for _ in 0..<2 {
            XCTAssertFalse(stall.observe(at: report, walkedCm: 60, rejected: true, exhausted: true))
        }
        XCTAssertTrue(stall.observe(at: report, walkedCm: 60, rejected: true, exhausted: true))
        XCTAssertFalse(stall.observe(at: report + Point2(0, -35), walkedCm: 60, rejected: true, exhausted: true))
    }

    func testR3PosteriorCanReacquireThroughExistingDoorOnly() throws {
        let target = Point2(750, 345)
        let far = Point2(1300, 325)
        let wallward = Point2(850, 355)
        let map = roomMap(open: true)
        XCTAssertFalse(map.wallMotionIsClear(from: report, to: wallward))
        let local = posterior([(target, 0.35), (wallward, 0.35), (far, 0.30)])
        XCTAssertTrue(local.exhausted)
        XCTAssertEqual(local.retained, [0])
        let fix = try XCTUnwrap(local.point)
        XCTAssertEqual(fix.distance(to: target), 0, accuracy: 1e-8)
        XCTAssertTrue(map.wallMotionIsClear(from: report, to: fix))

        let closed = posterior([(target, 0.60), (far, 0.40)], open: false)
        XCTAssertTrue(closed.exhausted)
        XCTAssertNil(closed.point)
        XCTAssertNil(posterior([(wallward, 0.60), (far, 0.40)]).point)
        XCTAssertNil(posterior([(far, 1)]).point)
    }

    func testDominantReachableModeIgnoresWideWeakShoulderButNotTie() throws {
        let target = Point2(750, 340), shoulder = Point2(880, 455)
        let far = Point2(1300, 325)
        let result = posterior([(target, 0.45), (shoulder, 0.18), (far, 0.37)])
        XCTAssertEqual(try XCTUnwrap(result.point).distance(to: target), 0, accuracy: 1e-8)
        XCTAssertEqual(result.retained, [0])
        XCTAssertNil(posterior([(target, 0.35), (shoulder, 0.35), (far, 0.30)]).point)
    }

    func testExistingLocalSupportOrSparseCandidateDoesNotRelocate() {
        let target = Point2(750, 345), far = Point2(1300, 325)
        let supported = posterior([(report, 0.15), (target, 0.55), (far, 0.30)])
        XCTAssertFalse(supported.exhausted)
        XCTAssertNil(supported.point)
        let sparse = posterior([(target, 0.20), (far, 0.80)])
        XCTAssertTrue(sparse.exhausted)
        XCTAssertNil(sparse.point)
    }

    private func makeTracker(map: WalkableMap, start: Point2) -> MagneticLocalizer {
        let feature = MagneticFeature(total: 48, vertical: -32, horizontal: 36)
        let sigma = MagneticFeature(total: 2, vertical: 2, horizontal: 2)
        let field = MagneticFieldMap(widthCm: 1500, heightCm: 800, cellCm: 50,
            cells: Array(repeating: feature, count: 480), sigmas: Array(repeating: sigma, count: 480))
        var config = MagneticConfig()
        config.wallTangentMotion = true
        config.wallStallRecovery = true
        config.sustainedClusterEvidence = true
        config.roomConstraints = true
        config.initialHeadingBiasSigmaDeg = 0
        config.headingBiasWalkDegPerM = 0
        config.initialScaleSigma = 0
        config.scaleWalkPerM = 0
        config.positionNoiseFraction = 0
        config.convergedPositionNoiseFraction = 0
        config.positionNoiseFloorCm = 0
        let tracker = MagneticLocalizer(field: field, walkable: map, config: config, seed: 5)
        tracker.reset(start: start, spreadCm: 0)
        return tracker
    }

    private func attemptDoorPassage(map: WalkableMap, shouldRecover: Bool, polls: Int) {
        let start = Point2(810, 455), target = Point2(725, 345), stride = Point2(0, -60)
        let tracker = makeTracker(map: map, start: start)
        var previous = start
        for step in 1...3 {
            tracker.setParticleCloudForTesting {
                $0.isMultiple(of: 3) ? target - stride : Point2(850, 385)
            }
            let e = tracker.step(delta: stride, feature: nil)
            XCTAssertTrue(map.wallMotionIsClear(from: previous, to: e.position))
            if step == 3 && shouldRecover {
                XCTAssertEqual(e.positionChange, .displayStallLocalRecovery)
                XCTAssertEqual(e.position.distance(to: target), 0, accuracy: 1e-6)
            } else {
                XCTAssertNotEqual(e.positionChange, .displayStallLocalRecovery)
                XCTAssertEqual(e.position.distance(to: start), 0, accuracy: 1e-6)
            }
            previous = e.position
            for _ in 0..<polls {
                let poll = tracker.step(delta: .zero, feature: nil)
                XCTAssertNil(poll.positionChange)
                XCTAssertEqual(poll.position.distance(to: previous), 0, accuracy: 1e-6)
            }
        }
    }

    func testMotionlessPollsDoNotEraseRejectedStridesOrTriggerRecovery() {
        attemptDoorPassage(map: roomMap(open: true), shouldRecover: true, polls: 3)
        attemptDoorPassage(map: roomMap(open: false), shouldRecover: false, polls: 3)
    }

    func testRestoredHomeSupportOrSuccessfulMovingStrideCancelsOldRejections() {
        let start = Point2(810, 455), target = Point2(725, 345), stride = Point2(0, -60)
        for idleWithHomeSupport in [true, false] {
            let tracker = makeTracker(map: roomMap(open: true), start: start)
            func rejectedStride() -> MagneticEstimate {
                tracker.setParticleCloudForTesting { $0.isMultiple(of: 3) ? target - stride : Point2(850, 385) }
                return tracker.step(delta: stride, feature: nil)
            }
            XCTAssertNil(rejectedStride().positionChange)
            XCTAssertNil(rejectedStride().positionChange)
            // Even sub-30 cm actual legal progress clears the rejected run.
            // Conversely, even with no motion, returned support clears it.
            tracker.setParticleCloudForTesting { _ in idleWithHomeSupport ? start : target }
            let e = tracker.step(delta: idleWithHomeSupport ? .zero : Point2(1, 0), feature: nil)
            XCTAssertFalse(e.displayGeometryRejected)
            XCTAssertNil(e.positionChange)
            if !idleWithHomeSupport { XCTAssertGreaterThan(e.position.distance(to: start), 0.5) }
            XCTAssertNil(rejectedStride().positionChange)
            XCTAssertNil(rejectedStride().positionChange)
            XCTAssertEqual(rejectedStride().positionChange, .displayStallLocalRecovery)
        }
    }

    func testLocalRecaptureCannotCrossThinFurnitureInDoorway() {
        // Its body is centred between two rows of raster cell centres; the
        // conventional raster/door test genuinely sees a clear chord here.
        let map = roomMap(open: true, obstructed: true)
        XCTAssertTrue(map.wallMotionIsClear(from: Point2(810, 455), to: Point2(725, 345)))
        attemptDoorPassage(map: map, shouldRecover: false, polls: 0)
        attemptDoorPassage(map: map, shouldRecover: false, polls: 3)
    }

    func testTrackerResumesAtReachableDoorModeAfterRepeatedRejectedReports() throws {
        let map = roomMap(open: true)
        let start = Point2(810, 455)
        let throughDoor = Point2(725, 345)
        XCTAssertTrue(map.wallMotionIsClear(from: start, to: throughDoor))
        let tracker = makeTracker(map: map, start: start)
        let stride = Point2(0, -60)
        var previous = start
        for step in 1...3 {
            // Independent R3 proposals persist, while the dominant raw mean
            // remains across the wall rather than in the door opening.
            tracker.setParticleCloudForTesting {
                $0.isMultiple(of: 3) ? throughDoor - stride : Point2(850, 385)
            }
            let e = tracker.step(delta: stride, feature: nil)
            XCTAssertTrue(e.converged)
            XCTAssertTrue(map.wallMotionIsClear(from: previous, to: e.position))
            if step < 3 {
                XCTAssertTrue(e.displayGeometryRejected)
                XCTAssertEqual(e.position.distance(to: start), 0, accuracy: 1e-6)
                XCTAssertNil(e.positionChange)
            } else {
                XCTAssertEqual(e.positionChange, .displayStallLocalRecovery)
                XCTAssertEqual(e.position.distance(to: throughDoor), 0, accuracy: 1e-6)
            }
            previous = e.position
        }
        let next = tracker.step(delta: stride, feature: nil)
        XCTAssertTrue(map.wallMotionIsClear(from: previous, to: next.position))
        XCTAssertLessThan(next.position.y, previous.y - 40)
    }
}
