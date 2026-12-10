import XCTest
@testable import HPASSKit

final class SurveyPathScreeningTests: XCTestCase {
    private typealias Screen = SurveyPathScreening
    private let grid = Screen.Grid(mapID: "test-floor", geometryVersion: 7, gridID: "grid-a")
    // 完全合成的短时钟，100 ms 不是对真实数据有效期的建议。
    private let now: Int64 = 1_000
    private let policy = Screen.Policy(maxAgeMs: 100)

    private func walk(_ id: String, at time: Int64 = 950, score: Int = 90, share: Double = 0.9,
                      cells: Set<Int> = [0], replaces: Set<String> = []) -> Screen.Summary {
        Screen.Summary(walkID: id, grid: grid, capturedAtMs: time, score: score, normalShare: share,
                       kept: true, excluded: false, coveredCells: cells, supersedes: replaces)
    }

    private func screen(_ walks: [Screen.Summary], policy p: Screen.Policy? = nil) throws -> Screen.Report {
        try Screen.evaluate(summaries: walks, targetCells: [0, 1, 2], grid: grid, nowMs: now, policy: p ?? policy)
    }

    func testBestPerCellIsNotLatestOrGlobalWinnerAndRepeatsCountOnce() throws {
        let a = walk("a", at: 910, score: 98, cells: [0])
        let b = walk("b", at: 990, score: 86, cells: [0, 1, 8])
        let first = try screen([a, a])
        XCTAssertEqual(first.cells[0]?.supportingWalkIDs, ["a"])
        XCTAssertEqual(first.cells[0]?.coverage, .thin)

        let c = walk("c", at: 980, score: 91, cells: [0])
        let result = try screen([a, b, c, b])
        XCTAssertEqual(result.cells[0]?.coverage, .coveredWell)
        XCTAssertEqual(result.cells[0]?.supportingWalkIDs, ["a", "c", "b"])
        XCTAssertEqual(result.cells[0]?.bestWalkID, "a")
        XCTAssertEqual(result.cells[1]?.coverage, .thin)
        XCTAssertEqual(result.cells[1]?.bestWalkID, "b")
        XCTAssertEqual(result.cells[2]?.coverage, .uncovered)
        XCTAssertNil(result.cells[2]?.bestWalkID)
        XCTAssertNil(result.cells[8])  // 不在目标区
        XCTAssertEqual(result.pathsToShow.map(\.walkID), ["a", "b"])
        XCTAssertEqual(result.pathsToShow.map(\.cellIDs), [Set([0]), Set([1])])
        XCTAssertEqual(result, try screen([c, b, a]))
    }

    func testRecencyBoundariesAndRankingTies() throws {
        let walks = [
            walk("expired", at: 899, score: 100),
            walk("boundary", at: 900, score: 80, share: 0.8),
            walk("equal-score", at: 990, share: 0.8),
            walk("c", at: 990), walk("b", at: 990), walk("z", at: now),
            walk("low-score", score: 79), walk("low-ar", share: 0.7999)
        ]
        let result = try screen(walks)
        XCTAssertEqual(result.rejected, ["expired": .expired, "low-score": .lowScore, "low-ar": .lowNormalShare])
        XCTAssertEqual(result.cells[0]?.supportingWalkIDs, ["z", "b", "c", "equal-score", "boundary"])
        XCTAssertEqual(result, try screen(Array(walks.reversed())))
    }

    func testMissingBadOrIncompatibleInputsCannotPaint() throws {
        typealias Mutation = (inout Screen.Summary) -> Void
        let cases: [(String, Screen.Rejection, Mutation)] = [
            ("", .invalidID, { _ in }),
            ("rejected", .notKept, { $0.kept = false }), ("kept?", .notKept, { $0.kept = nil }),
            ("excluded", .excludedOrUnknown, { $0.excluded = true }),
            ("excluded?", .excludedOrUnknown, { $0.excluded = nil }),
            ("geometry?", .incompatibleGrid, { $0.grid = nil }),
            ("version", .incompatibleGrid, { $0.grid = .init(mapID: "test-floor", geometryVersion: 8, gridID: "grid-a") }),
            ("floor", .incompatibleGrid, { $0.grid = .init(mapID: "other-floor", geometryVersion: 7, gridID: "grid-a") }),
            ("grid", .incompatibleGrid, { $0.grid = .init(mapID: "test-floor", geometryVersion: 7, gridID: "grid-b") }),
            ("score?", .invalidQuality, { $0.score = nil }), ("score!", .invalidQuality, { $0.score = 101 }),
            ("ar?", .invalidQuality, { $0.normalShare = nil }), ("ar!", .invalidQuality, { $0.normalShare = .nan }),
            ("ar>1", .invalidQuality, { $0.normalShare = 1.01 }),
            ("when?", .invalidTime, { $0.capturedAtMs = nil }), ("future", .invalidTime, { $0.capturedAtMs = 1_001 }),
            ("negative", .invalidTime, { $0.capturedAtMs = .min })
        ]
        var walks = [Screen.Summary]()
        var reasons = [String: Screen.Rejection]()
        for (id, reason, mutate) in cases {
            var s = walk(id)
            mutate(&s)
            walks.append(s)
            reasons[id] = reason
        }
        let result = try screen(walks)
        XCTAssertEqual(result.rejected, reasons)
        XCTAssertTrue(result.cells.values.allSatisfy { $0.coverage == .uncovered })
    }

    func testConflictingCopiesFailClosedInsteadOfPickingByArrival() throws {
        let original = walk("retry", score: 100)
        var excluded = original
        excluded.excluded = true
        let result = try screen([original, excluded, walk("ok")])
        XCTAssertEqual(result.rejected, ["retry": .conflictingSummary])
        XCTAssertEqual(result.cells[0]?.supportingWalkIDs, ["ok"])
        XCTAssertEqual(result, try screen([excluded, walk("ok"), original]))
    }

    func testSupersessionIsLocalStrictlyNewerAndOnlyByQualifiedWalks() throws {
        let a = walk("a", at: 910, cells: [0, 1])
        let b = walk("b", at: 920, cells: [0], replaces: ["a"])
        let c = walk("c", at: 930, cells: [0], replaces: ["b"])
        let tied = walk("tied", at: 930, cells: [0], replaces: ["c"])
        let older = walk("older", at: 905, cells: [1], replaces: ["a"])
        let bad = walk("bad", at: 990, share: 0.3, cells: [0, 1], replaces: ["c", "a"])
        let result = try screen([c, a, bad, older, tied, b])
        XCTAssertEqual(result.cells[0]?.supportingWalkIDs, ["c", "tied"])
        XCTAssertEqual(result.cells[0]?.coverage, .thin)
        XCTAssertEqual(result.cells[1]?.supportingWalkIDs, ["a", "older"])
        XCTAssertEqual(result.rejected, ["bad": .lowNormalShare])
    }

    func testDisplayMasksExcludeSupersededPathAndKeepDisjointCellsTogether() throws {
        let old = walk("old", at: 910, cells: [0, 2])
        let replacement = walk("new", at: 920, cells: [0, 2], replaces: ["old"])
        let result = try screen([old, replacement])
        XCTAssertEqual(result.pathsToShow.map(\.walkID), ["new"])
        XCTAssertEqual(result.pathsToShow.first?.cellIDs, Set([0, 2]))
        XCTAssertEqual(result.cells[1]?.coverage, .uncovered)
    }

    func testPolicyIsExplicitAndInvalidConfigurationCannotProduceCoverage() throws {
        let strict = Screen.Policy(minimumScore: 96, minimumNormalShare: 0.99, wellWalks: 2, maxAgeMs: 0)
        let a = walk("a", at: now, score: 96, share: 0.99)
        let b = walk("b", at: now, score: 97, share: 1)
        XCTAssertEqual(try screen([a, b], policy: strict).cells[0]?.coverage, .coveredWell)
        for invalid in [Screen.Policy(minimumScore: -1, maxAgeMs: 100),
                        Screen.Policy(minimumNormalShare: .nan, maxAgeMs: 100),
                        Screen.Policy(wellWalks: 1, maxAgeMs: 100), Screen.Policy(maxAgeMs: -1)] {
            XCTAssertThrowsError(try screen([a, b], policy: invalid))
        }
        XCTAssertThrowsError(try Screen.evaluate(summaries: [], targetCells: [-1], grid: grid, nowMs: now, policy: policy))
    }
}
