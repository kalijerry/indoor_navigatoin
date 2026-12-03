import XCTest
@testable import HPASSKit

final class ChallengerRelocationTests: XCTestCase {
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
