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

    func testHandoffPreservesAliasedModesAndProjectsPoseToCurrentOdometry() {
        let map = field(alias: true)
        var sequence = observations(from: map)
        sequence.collectRanking = true
        sequence.observe(delta: Point2(0, 45), feature: nil)
        let proposals = sequence.proposals(field: map, endpoints: [end, other], walkable: nil, rooms: nil)
            .sorted { $0.candidate.endpoint.y < $1.candidate.endpoint.y }
        XCTAssertEqual(proposals.count, 2)
        for (proposal, endpoint) in zip(proposals, [end, other]) {
            XCTAssertEqual(proposal.candidate.endpoint, endpoint)
            XCTAssertEqual(proposal.position.x, endpoint.x + 45, accuracy: 0.01)
            XCTAssertEqual(proposal.position.y, endpoint.y, accuracy: 0.01)
            XCTAssertEqual(proposal.candidate.headingRad, 3 * .pi / 2, accuracy: 0.01)
            XCTAssertEqual(proposal.candidate.scale, 1, accuracy: 0.01)
            XCTAssertEqual(proposal.offset.vertical, 13, accuracy: 0.01)
        }
        sequence.observe(delta: Point2(0, 40), feature: nil)
        XCTAssertTrue(sequence.proposals(field: map, endpoints: [end, other], walkable: nil, rooms: nil).isEmpty)
    }

    func testHandoffKeepsTheTurnInTheRelativePath() throws {
        let path = [
            Point2(150, 150), Point2(250, 150), Point2(350, 150), Point2(450, 150),
            Point2(450, 250), Point2(450, 350), Point2(450, 450), Point2(450, 550)
        ]
        let cells: [MagneticFeature?] = (0..<64).map { index in
            MagneticFeature(total: 50, vertical: 27 + Double(index * 13 % 17),
                            horizontal: 18 + Double(index * 7 % 11))
        }
        let sigma = MagneticFeature(total: 1, vertical: 1, horizontal: 1)
        let map = MagneticFieldMap(widthCm: 800, heightCm: 800, cellCm: 100, cells: cells,
                                   sigmas: Array(repeating: sigma, count: cells.count))
        var sequence = ColdMagneticSequence()
        sequence.collectRanking = true
        var previous = path[0]
        for point in path {
            let delta = point - previous
            sequence.observe(delta: Point2(-delta.y, delta.x), feature: map.sample(at: point)?.mean)
            previous = point
        }
        let endpoint = try XCTUnwrap(path.last)
        let proposal = try XCTUnwrap(sequence.proposals(field: map, endpoints: [endpoint, Point2(650, 650)],
                                                        walkable: nil, rooms: nil).first)
        XCTAssertEqual(proposal.position, endpoint)
        XCTAssertEqual(proposal.candidate.headingRad, 3 * .pi / 2, accuracy: 0.01)
        XCTAssertEqual(proposal.candidate.errorUT, 0, accuracy: 0.01)
    }

    func testParticleHandoffWaitsForFreshObservationsAndRepeatsAfterGlobalReset() {
        let map = field()
        var config = MagneticConfig()
        config.coldSequenceHandoff = true
        config.coldStartParticleCount = 360
        config.particleCount = 120
        config.coldMinPathCm = 600
        config.hybridOffset = true
        config.roughenCm = 10
        let localizer = MagneticLocalizer(field: map, config: config, seed: 23)
        let offset = MagneticFeature(total: 3, vertical: 13, horizontal: -9)
        for trial in 0..<2 {
            for i in 0...11 {
                let point = Point2(150 + Double(i) * 100, 50)
                let feature = map.sample(at: point)!.mean + offset
                // Past the first sequence-ready window, reused readings cannot confirm it.
                localizer.step(delta: Point2(0, i == 0 ? 0 : 100), feature: feature, magneticReadingFresh: i != 7)
                XCTAssertEqual(localizer.sequenceHandoffOccurred, i >= 6, "trial \(trial), step \(i)")
                if i < 9 { XCTAssertFalse(localizer.isConverged, "trial \(trial), step \(i)") }
            }
            XCTAssertTrue(localizer.isConverged, "trial \(trial)")
            XCTAssertLessThan(localizer.estimate().position.distance(to: Point2(1_250, 50)), 100)
            localizer.declareLost()
            XCTAssertFalse(localizer.sequenceHandoffOccurred)
            XCTAssertFalse(localizer.isConverged)
            XCTAssertEqual(localizer.searchPathCm, 0)
            XCTAssertGreaterThan(localizer.weightedSpread().spreadCm, 300)
        }
    }
}
