import Foundation
import XCTest
@testable import HPASSKit

final class RewalkPlanTests: XCTestCase {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func start(_ day: Int, _ hour: Int) -> Date {
        utc.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour))!
    }

    private func record(_ plan: inout RewalkPlan, day: Int, hour: Int) throws {
        let walk = try XCTUnwrap(plan.nextWalk)
        let session = "session-\(plan.doneCount)"
        let date = start(day, hour)
        XCTAssertNil(plan.reasonCannotStart(at: date, calendar: utc))
        try plan.complete(walkID: walk.id, sessionID: session, date: date, calendar: utc)
    }

    func testPreassignedRolesAndAlternatingDirections() {
        let plan = RewalkPlan(route: "环线", segment: "走廊 1", firstDirection: .reverse)
        XCTAssertEqual(plan.walks.map(\.role), [.base, .evidence, .evidence, .evidence, .evidence, .blind])
        XCTAssertEqual(plan.walks.map { $0.role.kind }, ["survey", "survey", "survey", "survey", "survey", "live"])
        XCTAssertEqual(plan.walks.map(\.direction), [.reverse, .forward, .reverse, .forward, .reverse, .forward])
        XCTAssertEqual(Set(plan.walks.map(\.id)).count, 6)
        XCTAssertTrue(plan.walks.allSatisfy { $0.status == .todo && $0.sessionID == nil })
        XCTAssertEqual(plan.nextWalk?.role, .base)
        XCTAssertEqual(plan.doneCount, 0)
        XCTAssertFalse(plan.isComplete)
    }

    func testNotesTagsSessionAndStartDaySurviveRestartAndTimeZoneChange() throws {
        var site = utc
        site.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let timestamp = start(7, 16) // 00:00 on the 8th at the site
        var plan = RewalkPlan(route: "往返线", segment: "连接段")
        let walk = try XCTUnwrap(plan.nextWalk)
        try plan.complete(walkID: walk.id, sessionID: "s1", date: timestamp,
                          notes: "路口短暂停留", tags: ["人流", "推车"], calendar: site)
        let resumed = try JSONDecoder().decode(RewalkPlan.self, from: JSONEncoder().encode(plan))
        XCTAssertEqual(resumed, plan)
        XCTAssertEqual(resumed.id, plan.id)
        XCTAssertEqual(resumed.nextWalk?.role, .evidence)
        let actual = resumed.walks[0]
        XCTAssertEqual(actual.date, timestamp)
        XCTAssertEqual(actual.localDay, "2026-12-08")
        XCTAssertEqual(actual.dayPart, .morning)
        XCTAssertEqual(actual.sessionID, "s1")
        XCTAssertEqual(actual.tags, ["人流", "推车"])
        XCTAssertEqual(actual.notes, "路口短暂停留")
        XCTAssertEqual(resumed.dayCount, 1)
        XCTAssertEqual(resumed.evidenceDayCount, 0)
        XCTAssertTrue(resumed.evidenceDayParts.isEmpty)
    }

    func testRecordIsOrderedAndOneSessionCannotFillTwoSlots() throws {
        var plan = RewalkPlan(route: "环线", segment: "走廊 1")
        let original = plan
        XCTAssertThrowsError(try plan.complete(walkID: original.walks[1].id, sessionID: "wrong-slot", date: start(1, 9)))
        XCTAssertThrowsError(try plan.complete(walkID: original.walks[0].id, sessionID: "  ", date: start(1, 9)))
        XCTAssertEqual(plan, original)
        try record(&plan, day: 1, hour: 10)
        let afterBase = plan
        XCTAssertThrowsError(try plan.complete(walkID: original.walks[0].id, sessionID: "retry", date: start(1, 11)))
        XCTAssertThrowsError(try plan.complete(walkID: original.walks[1].id, sessionID: "session-0", date: start(1, 11)))
        XCTAssertEqual(plan, afterBase)
    }

    func testBaseAndBlindExcludedFromEvidenceDiversity() throws {
        var plan = RewalkPlan(route: "环线", segment: "走廊 1")
        try record(&plan, day: 1, hour: 14) // base does not supply an afternoon or an independent evidence day
        for day in [2, 2, 3] { try record(&plan, day: day, hour: 9) }
        XCTAssertEqual(plan.doneCount, 4)
        XCTAssertEqual(plan.dayCount, 3)
        XCTAssertEqual(plan.evidenceDayCount, 2)
        XCTAssertEqual(plan.evidenceDayParts, [.morning])
        let lastEvidence = try XCTUnwrap(plan.nextWalk)
        for (day, hour) in [(3, 10), (3, 14), (4, 11)] {
            let attempt = start(day, hour)
            XCTAssertNotNil(plan.reasonCannotStart(at: attempt, calendar: utc))
            XCTAssertThrowsError(try plan.complete(walkID: lastEvidence.id, sessionID: "unusable", date: attempt, calendar: utc))
            XCTAssertEqual(plan.nextWalk?.id, lastEvidence.id)
            XCTAssertEqual(plan.doneCount, 4)
        }
        try record(&plan, day: 4, hour: 12)
        XCTAssertEqual(plan.evidenceDayCount, 3)
        XCTAssertEqual(plan.evidenceDayParts, [.morning, .afternoon])
        XCTAssertFalse(plan.isComplete)
        XCTAssertEqual(plan.nextWalk?.role, .blind)
        try record(&plan, day: 5, hour: 9)
        XCTAssertEqual(plan.doneCount, 6)
        XCTAssertEqual(plan.dayCount, 5)
        XCTAssertEqual(plan.evidenceDayCount, 3)
        XCTAssertTrue(plan.isComplete)
        XCTAssertNil(plan.nextWalk)
        XCTAssertNotNil(plan.reasonCannotStart(at: start(6, 9), calendar: utc))
    }

    func testSuggestedSamplingScheduleFitsAndCannotUseAllSlotsInOneDay() throws {
        var plan = RewalkPlan(route: "环线", segment: "走廊 1")
        try record(&plan, day: 4, hour: 8) // base
        try record(&plan, day: 4, hour: 9)
        try record(&plan, day: 4, hour: 15)
        // Even with afternoon covered, the two remaining slots require two more dates.
        XCTAssertNotNil(plan.reasonCannotStart(at: start(4, 16), calendar: utc))
        try record(&plan, day: 5, hour: 9)
        XCTAssertNotNil(plan.reasonCannotStart(at: start(5, 15), calendar: utc))
        try record(&plan, day: 6, hour: 14)
        try record(&plan, day: 6, hour: 15)
        XCTAssertTrue(plan.isComplete)
    }
}
