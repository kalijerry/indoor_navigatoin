import XCTest
@testable import HPASSKit

final class ColdMagneticSequenceTests: XCTestCase {
    private let end = Point2(1_050, 50)
    private let other = Point2(1_050, 650)

    private func field(alias: Bool = false, hole: Bool = false) -> MagneticFieldMap {
        let vertical = [0.0, 4, -4, 9, 0, -7, 8, -6, 3, 6, -1, 8, -9, 2]
        let horizontal = [0.0, -6, 8, 0, 1, 4, -9, 6, 3, -3, 8, -10, 4, 3]
        let cells: [MagneticFeature?] = (0..<98).map { i in
            let row = i / 14, col = i % 14
            guard row == 0 || row == 6 else { return nil }
            if hole && row == 0 && (4...7).contains(col) { return nil }
            let signal = row == 0 || alias
            return MagneticFeature(total: 50, vertical: 30 + (signal ? vertical[col] : 0),
                                   horizontal: 26 + (signal ? horizontal[col] : 0))
        }
        let sigma = MagneticFeature(total: 1, vertical: 1, horizontal: 1)
        return MagneticFieldMap(widthCm: 1_400, heightCm: 700, cellCm: 100,
                                cells: cells, sigmas: Array(repeating: sigma, count: cells.count))
    }

    private func observations(from field: MagneticFieldMap) -> ColdMagneticSequence {
        var sequence = ColdMagneticSequence()
        for i in 0...8 {
            let f = field.sample(at: Point2(250 + Double(i) * 100, 50))!.mean
            // Device/world odometry is rotated by 90 degrees and has a constant sensor bias.
            sequence.observe(delta: Point2(0, i == 0 ? 0 : 100),
                             feature: MagneticFeature(total: f.total, vertical: f.vertical + 13, horizontal: f.horizontal - 9))
        }
        return sequence
    }

    func testUniqueMagneticSequenceChecksAgreementWithTheParticleFix() {
        let map = field()
        var sequence = observations(from: map)
        XCTAssertTrue(sequence.agrees(with: end, field: map, endpoints: [end, other], walkable: nil, rooms: nil))
        XCTAssertFalse(sequence.agrees(with: other, field: map, endpoints: [end, other], walkable: nil, rooms: nil))
    }

    func testAliasedUnmappedAndSingleCandidateWindowsAbstain() {
        let map = field()
        var sequence = observations(from: map)
        XCTAssertFalse(sequence.agrees(with: end, field: field(alias: true), endpoints: [end, other], walkable: nil, rooms: nil))
        sequence = observations(from: map)
        XCTAssertFalse(sequence.agrees(with: end, field: field(hole: true), endpoints: [end, other], walkable: nil, rooms: nil))
        sequence = observations(from: map)
        XCTAssertFalse(sequence.agrees(with: end, field: map, endpoints: [end], walkable: nil, rooms: nil))
    }

    func testVetoAllowsUnavailableEvidenceButRejectsAConflictingWinner() {
        let map = field()
        var empty = ColdMagneticSequence()
        XCTAssertTrue(empty.agrees(with: end, field: map, endpoints: [end, other],
                                   walkable: nil, rooms: nil, allowUnavailable: true))
        var sequence = observations(from: map)
        XCTAssertFalse(sequence.agrees(with: other, field: map, endpoints: [end, other],
                                       walkable: nil, rooms: nil, allowUnavailable: true))
        XCTAssertTrue(sequence.agrees(with: end, field: map, endpoints: [end, other],
                                      walkable: nil, rooms: nil, allowUnavailable: true))
    }

    func testMissingReadingsAndWorkLimitAbstain() {
        let map = field()
        var sequence = observations(from: map)
        sequence.observe(delta: Point2(0, 200), feature: nil)
        XCTAssertFalse(sequence.agrees(with: end, field: map, endpoints: [end, other], walkable: nil, rooms: nil))
        sequence = observations(from: map)
        let endpoints = Array(repeating: end, count: 3_001)
        XCTAssertFalse(sequence.agrees(with: end, field: map, endpoints: endpoints, walkable: nil, rooms: nil))
    }

    func testExplicitInvalidationDiscardsKnownPositionAndHeading() {
        var config = MagneticConfig()
        config.coldSequenceValidation = true
        config.coldStartParticleCount = 360
        config.uniformHeadingWhenUnknown = false
        let localizer = MagneticLocalizer(field: field(), config: config, seed: 23)
        localizer.reset(start: end, spreadCm: 0)
        XCTAssertTrue(localizer.isConverged)
        localizer.declareLost()
        XCTAssertFalse(localizer.isConverged)
        XCTAssertFalse(localizer.startedFromPrior)
        XCTAssertEqual(localizer.searchPathCm, 0)
        XCTAssertGreaterThan(localizer.weightedSpread().spreadCm, 300)
        XCTAssertTrue(localizer.headingBiasHistogram().allSatisfy { $0 > 0.03 })
    }
}
