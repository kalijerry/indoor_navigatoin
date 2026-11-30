import XCTest
@testable import HPASSKit

final class SequencePersistenceAuditTests: XCTestCase {
    private let vertical = [0.0, 4, -4, 9, 0, -7, 8, -6, 3, 6, -1, 8, -9, 2]
    private let horizontal = [0.0, -6, 8, 0, 1, 4, -9, 6, 3, -3, 8, -10, 4, 3]

    private func fixture(distinctContinuation: Bool) -> MagneticFieldMap {
        let cells: [MagneticFeature?] = (0..<98).map { i in
            let row = i / 14, col = i % 14
            guard row == 0 || row == 6 else { return nil }
            let distinct = distinctContinuation && row == 6 && col > 10
            let prefixMismatch = distinctContinuation && row == 6 && col == 5 ? 0.4 : 0
            return MagneticFeature(total: 50, vertical: 30 + vertical[col] + prefixMismatch + (distinct ? 14 : 0),
                                   horizontal: 26 + horizontal[col] - (distinct ? 8 : 0))
        }
        let sigma = MagneticFeature(total: 1, vertical: 1, horizontal: 1)
        return MagneticFieldMap(widthCm: 1_400, heightCm: 700, cellCm: 100,
                                cells: cells, sigmas: Array(repeating: sigma, count: cells.count))
    }

    private func samples(from map: MagneticFieldMap) throws -> [SequenceRetrievalAudit.Sample] {
        try (0...11).map { i in
            let feature = try XCTUnwrap(map.sample(at: Point2(250 + Double(i) * 100, i <= 8 ? 50 : 650))).mean
            return .init(position: Point2(0, Double(i) * 100), distanceCm: Double(i) * 100,
                         vertical: feature.vertical + 11, horizontal: feature.horizontal - 7,
                         motionMs: Int64(i * 500 + 100), magneticMs: Int64(i * 500 + 80))
        }
    }

    func testContinuationResolvesAliasUsingOnlyFixedPrefixBias() throws {
        let map = fixture(distinctContinuation: true)
        let input = try samples(from: map)
        let result = try SequencePersistenceAudit.evaluate(
            .init(prefix: Array(input.prefix(9)), continuation: Array(input.dropFirst(9))),
            field: map, walkable: nil, rooms: nil
        )
        XCTAssertEqual(result.checkpoints, [1, 2])
        XCTAssertEqual(result.candidates.prefix(2).map(\.endpoint), [Point2(1_050, 50), Point2(1_050, 650)])
        XCTAssertEqual(result.stableWinner, 1)
        XCTAssertEqual(result.winners, [1, 1])
        XCTAssertEqual(try XCTUnwrap(result.candidates[1].checks.last ?? nil).futureRMS, 0.4 / (9 * sqrt(2)), accuracy: 1e-10)
        XCTAssertEqual(try XCTUnwrap(result.candidates[0].checks.last ?? nil).futureRMS, sqrt(130), accuracy: 1e-10)
    }

    func testInfeasibleInterveningUpdateCannotBeSkipped() throws {
        let map = fixture(distinctContinuation: true)
        let input = try samples(from: map)
        let floor = [Point2(0, 0), Point2(1_400, 0), Point2(1_400, 700), Point2(0, 700)]
        let shelf = ShelfRect(code: "interruption", x: 1_150, y: 650, width: 30, height: 30, rotation: 0)
        let walkable = WalkableMap(floor: [floor], obstacles: [shelf], widthCm: 1_400, heightCm: 700,
                                   cellCm: 10, marginCm: 0)
        let result = try SequencePersistenceAudit.evaluate(
            .init(prefix: Array(input.prefix(9)), continuation: Array(input.dropFirst(9))),
            field: map, walkable: walkable, rooms: nil
        )
        let blocked = try XCTUnwrap(result.candidates.first { $0.endpoint == Point2(1_050, 650) })
        XCTAssertEqual(blocked.checks.count, 2)
        XCTAssertTrue(blocked.checks.allSatisfy { $0 == nil })
        XCTAssertNotNil(result.candidates.first?.checks[0])
    }

    func testUnresolvedAliasAndReusedPacketAbstain() throws {
        let map = fixture(distinctContinuation: false)
        let input = try samples(from: map)
        let prefix = Array(input.prefix(9))
        let continuation = Array(input.dropFirst(9))
        let result = try SequencePersistenceAudit.evaluate(.init(prefix: prefix, continuation: continuation),
                                                            field: map, walkable: nil, rooms: nil)
        XCTAssertEqual(result.winners, [0, 0])
        XCTAssertNil(result.stableWinner)
        let samePacket = SequenceRetrievalAudit.Sample(position: continuation[0].position, distanceCm: 900,
                                                       vertical: 1, horizontal: 2, motionMs: 4_101,
                                                       magneticMs: prefix[8].magneticMs)
        XCTAssertThrowsError(try SequencePersistenceAudit.evaluate(.init(prefix: prefix, continuation: [samePacket]),
                                                                    field: map, walkable: nil, rooms: nil))
    }
}
