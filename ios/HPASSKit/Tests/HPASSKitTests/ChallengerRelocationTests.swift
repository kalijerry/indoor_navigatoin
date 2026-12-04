import XCTest
@testable import HPASSKit

extension MagneticLocalizer.ChallengerDuel {
    // Existing duel fixtures present one distinct physical reading per motion tick.
    @discardableResult
    mutating func record(gain: Double, window: ClosedRange<Int>, candidate: Point2) -> Bool {
        record(gain: gain, window: .init(steps: window, sources: window), candidate: candidate)
    }
}

final class ChallengerRelocationTests: XCTestCase {
    private func dividedFloor() -> WalkableMap {
        let near = MapUnit(id: "near", category: "room", polygon: [
            Point2(0, 0), Point2(1500, 0), Point2(1500, 400), Point2(0, 400),
        ])
        let far = MapUnit(id: "far", category: "room", polygon: [
            Point2(0, 400), Point2(1500, 400), Point2(1500, 800), Point2(0, 800),
        ])
        let center = Point2(750, 400)
        let wall = MapRect(center: center, width: 1500, thickness: 10, rotationDeg: 0)
        let door = MapRect(center: center, width: 100, thickness: 12, rotationDeg: 0)
        return WalkableMap(units: [near, far], doors: [door], walls: [wall], obstacles: [],
                           widthCm: 1500, heightCm: 800)
    }

    func testScoredWindowsSharingAHeldSensorSampleCannotCorroborate() throws {
        let a = MagneticFeature(total: 48, vertical: -32, horizontal: 36)
        let b = MagneticFeature(total: 47, vertical: -31, horizontal: 35)
        let count = 20 * 20
        let field = MagneticFieldMap(widthCm: 1000, heightCm: 1000, cellCm: 50,
                                     cells: Array(repeating: a, count: count),
                                     sigmas: Array(repeating: MagneticFeature(total: 2, vertical: 2, horizontal: 2), count: count))
        var config = MagneticConfig()
        config.updateDistanceCm = 20
        config.particleCount = 64
        let loc = MagneticLocalizer(field: field, walkable: nil, config: config, seed: 9)
        let point = Point2(200, 200)
        loc.reset(start: point, spreadCm: 0)
        func tick(_ feature: MagneticFeature, fresh: Bool, trust: Double = 1) -> MagneticLocalizer.MagneticEvidenceWindow? {
            loc.step(delta: Point2(10, 0), feature: feature, trust: trust, magneticReadingFresh: fresh)
            return loc.completedFreshMagneticWindow
        }

        // First score includes A; next score is an average of held A and fresh B.
        // Motion tick numbers are disjoint but these scores are not independent.
        XCTAssertNil(tick(a, fresh: true))
        let first = try XCTUnwrap(tick(a, fresh: false))
        XCTAssertNil(tick(a, fresh: false))
        let second = try XCTUnwrap(tick(b, fresh: true))
        XCTAssertFalse(first.steps.overlaps(second.steps))
        XCTAssertTrue(first.sources.overlaps(second.sources))
        var duel = MagneticLocalizer.ChallengerDuel()
        XCTAssertTrue(duel.record(gain: 10, window: first, candidate: point))
        XCTAssertFalse(duel.record(gain: 10, window: second, candidate: point))
        XCTAssertFalse(duel.supportsRelocation(threshold: log(100), corroborate: true))

        // A fresh read may have the exact same vector. A zero-weight held sample
        // at the next boundary contributed no magnetic value to that next score.
        XCTAssertNil(tick(b, fresh: true))
        let third = try XCTUnwrap(tick(b, fresh: false))
        XCTAssertNil(tick(b, fresh: false, trust: 0))
        let fourth = try XCTUnwrap(tick(b, fresh: true))
        XCTAssertFalse(third.sources.overlaps(fourth.sources))
        XCTAssertTrue(duel.record(gain: 10, window: third, candidate: point))
        XCTAssertTrue(duel.supportsRelocation(threshold: log(100), corroborate: true),
                      "a mixed spacer must not permanently starve a valid relocation")
        var clean = MagneticLocalizer.ChallengerDuel()
        XCTAssertTrue(clean.record(gain: 10, window: third, candidate: point))
        XCTAssertTrue(clean.record(gain: 10, window: fourth, candidate: point))
        XCTAssertTrue(clean.supportsRelocation(threshold: log(100), corroborate: true))
    }

    func testContradictorySharedWindowClearsSupportEvenThoughItCannotBeScoredAgain() {
        let point = Point2(10, 10)
        var duel = MagneticLocalizer.ChallengerDuel()
        XCTAssertTrue(duel.record(gain: 12, window: .init(steps: 1...2, sources: 1...2), candidate: point))
        XCTAssertFalse(duel.record(gain: -1, window: .init(steps: 3...4, sources: 2...4), candidate: point))
        XCTAssertTrue(duel.record(gain: 12, window: .init(steps: 5...6, sources: 4...6), candidate: point))
        XCTAssertFalse(duel.supportsRelocation(threshold: log(100), corroborate: true))
    }

    func testKnownSealedWallVetoesAnOtherwiseStrongTwoWindowDuel() {
        let floor = dividedFloor()
        let point = Point2(925, 345)
        let acrossWall = Point2(925, 455)
        let threshold = log(100.0)
        var distanceOnly = MagneticLocalizer.ChallengerDuel()
        XCTAssertTrue(distanceOnly.record(gain: 10, window: 1...3, candidate: point))
        distanceOnly.advance(walkedCm: 110)
        XCTAssertTrue(distanceOnly.record(gain: 10, window: 4...6, candidate: acrossWall))
        XCTAssertTrue(distanceOnly.supportsRelocation(threshold: threshold, corroborate: true))

        var checked = MagneticLocalizer.ChallengerDuel()
        checked.traceGeometry(at: point, walkable: floor)
        XCTAssertTrue(checked.record(gain: 10, window: 1...3, candidate: point))
        checked.advance(walkedCm: 110)
        checked.traceGeometry(at: acrossWall, walkable: floor)
        XCTAssertEqual(checked.updates, 0, "losing a legal path immediately clears support")
        XCTAssertFalse(checked.record(gain: 10, window: 4...6, candidate: acrossWall))
        XCTAssertEqual(checked.updates, 0)
        XCTAssertFalse(checked.supportsRelocation(threshold: threshold, corroborate: true))
    }

    func testCloseOppositeWallWindowsCannotCorroborateEvenIfCandidateReturns() {
        let floor = dividedFloor()
        let point = Point2(925, 345)
        let acrossWall = Point2(925, 455)
        XCTAssertTrue(floor.isWalkable(point))
        XCTAssertTrue(floor.isWalkable(acrossWall))
        XCTAssertFalse(floor.wallMotionIsClear(from: point, to: acrossWall))
        var duel = MagneticLocalizer.ChallengerDuel()
        let threshold = log(100.0)

        duel.traceGeometry(at: point, walkable: floor)
        XCTAssertTrue(duel.record(gain: 15, window: 1...3, candidate: point))
        duel.advance(walkedCm: 110)
        duel.traceGeometry(at: acrossWall, walkable: floor)
        duel.traceGeometry(at: point, walkable: floor)
        XCTAssertFalse(duel.record(gain: 20, window: 4...6, candidate: point))
        XCTAssertFalse(duel.supportsRelocation(threshold: threshold, corroborate: true))

        // Avoid permanent lockout: genuinely new coherent evidence can rebuild support.
        duel.traceGeometry(at: point + Point2(25, 0), walkable: floor)
        XCTAssertTrue(duel.record(gain: 15, window: 7...9, candidate: point + Point2(25, 0)))
        XCTAssertFalse(duel.supportsRelocation(threshold: threshold, corroborate: true))
        duel.traceGeometry(at: point + Point2(50, 0), walkable: floor)
        XCTAssertTrue(duel.record(gain: 15, window: 10...12, candidate: point + Point2(50, 0)))
        XCTAssertTrue(duel.supportsRelocation(threshold: threshold, corroborate: true))
    }

    func testWalkThroughRealDoorCorroboratesEvenWhenWindowChordCrossesWall() {
        let floor = dividedFloor()
        let start = Point2(925, 345)
        let beforeDoor = Point2(750, 345)
        let afterDoor = Point2(750, 455)
        let end = Point2(925, 455)
        XCTAssertFalse(floor.wallMotionIsClear(from: start, to: end))
        XCTAssertTrue(floor.wallMotionIsClear(from: start, to: beforeDoor))
        XCTAssertTrue(floor.wallMotionIsClear(from: beforeDoor, to: afterDoor))
        XCTAssertTrue(floor.wallMotionIsClear(from: afterDoor, to: end))
        var duel = MagneticLocalizer.ChallengerDuel()

        duel.traceGeometry(at: start, walkable: floor)
        XCTAssertTrue(duel.record(gain: 10, window: 1...3, candidate: start))
        duel.advance(walkedCm: 175)
        duel.traceGeometry(at: beforeDoor, walkable: floor)
        duel.advance(walkedCm: 110)
        duel.traceGeometry(at: afterDoor, walkable: floor)
        duel.advance(walkedCm: 175)
        duel.traceGeometry(at: end, walkable: floor)
        XCTAssertTrue(duel.record(gain: 10, window: 4...6, candidate: end))
        XCTAssertTrue(duel.supportsRelocation(threshold: log(100.0), corroborate: true))
    }

    func testMissingGeometryTickCannotHideASealedWallCrossing() {
        let floor = dividedFloor()
        let before = Point2(925, 345)
        let after = Point2(925, 455)
        XCTAssertFalse(floor.wallMotionIsClear(from: before, to: after))
        var duel = MagneticLocalizer.ChallengerDuel()
        let threshold = log(100.0)

        duel.traceGeometry(at: before, walkable: floor)
        XCTAssertTrue(duel.record(gain: 10, window: 1...3, candidate: before))
        duel.interruptGeometry()
        duel.traceGeometry(at: after, walkable: floor)
        XCTAssertFalse(duel.record(gain: 20, window: 4...6, candidate: after))
        duel.traceGeometry(at: after, walkable: floor)
        XCTAssertTrue(duel.record(gain: 10, window: 7...9, candidate: after))
        XCTAssertFalse(duel.supportsRelocation(threshold: threshold, corroborate: true))
        duel.traceGeometry(at: after, walkable: floor)
        XCTAssertTrue(duel.record(gain: 10, window: 10...12, candidate: after))
        XCTAssertTrue(duel.supportsRelocation(threshold: threshold, corroborate: true))
    }

    func testDistantCandidateChangeRestartsCorroboration() {
        var duel = MagneticLocalizer.ChallengerDuel()
        let threshold = log(100.0)
        duel.record(gain: 20, window: 1...3, candidate: Point2(100, 100))
        XCTAssertFalse(duel.supportsRelocation(threshold: threshold, corroborate: false))
        duel.advance(walkedCm: 60)
        duel.record(gain: 20, window: 4...6, candidate: Point2(900, 100))
        XCTAssertEqual(duel.updates, 1)
        XCTAssertFalse(duel.supportsRelocation(threshold: threshold, corroborate: true))
        duel.advance(walkedCm: 60)
        duel.record(gain: 5, window: 7...9, candidate: Point2(955, 100))
        XCTAssertTrue(duel.supportsRelocation(threshold: threshold, corroborate: true))
    }

    func testUnusableWindowCannotCorroborateOrCarryPriorEvidence() {
        var duel = MagneticLocalizer.ChallengerDuel()
        let point = Point2(900, 400)
        duel.record(gain: 12, window: 1...3, candidate: point)
        XCTAssertFalse(duel.record(gain: 12, window: nil, candidate: point))
        duel.record(gain: 12, window: 4...6, candidate: point)
        XCTAssertFalse(duel.supportsRelocation(threshold: log(100.0), corroborate: false))
    }

    func testOverlappingWindowCannotCountAsIndependentEvidence() {
        var duel = MagneticLocalizer.ChallengerDuel()
        let point = Point2(900, 400)
        duel.record(gain: 12, window: 1...3, candidate: point)
        XCTAssertFalse(duel.record(gain: 12, window: 3...5, candidate: point))
        XCTAssertEqual(duel.updates, 0)
        duel.record(gain: 12, window: 6...8, candidate: point)
        XCTAssertFalse(duel.supportsRelocation(threshold: log(100.0), corroborate: false))
    }
}
