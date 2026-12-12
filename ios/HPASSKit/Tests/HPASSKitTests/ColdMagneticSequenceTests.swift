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

    func testCachedWinnerMovesBeforeTheNextSampleWithoutRepeatingSearch() throws {
        let map = field(), endpoints = [end, other]
        var sequence = observations(from: map)
        sequence.collectRanking = true
        XCTAssertTrue(sequence.agrees(with: end, field: map, endpoints: endpoints, walkable: nil, rooms: nil))
        sequence.observe(delta: Point2(0, 45), feature: nil)
        // The cached endpoint is x=1050. Rotating the last 45 cm puts the user at x=1095.
        // On opposite sides of the 150 cm gate, using x=1050 reverses both decisions.
        XCTAssertTrue(sequence.agrees(with: Point2(1225, 50), field: map, endpoints: endpoints, walkable: nil, rooms: nil))
        XCTAssertFalse(sequence.agrees(with: Point2(925, 50), field: map, endpoints: endpoints,
                                       walkable: nil, rooms: nil, allowUnavailable: true))
        let first = try XCTUnwrap(sequence.diagnostics(field: map, endpoints: endpoints, walkable: nil, rooms: nil).first)
        let proposal = try XCTUnwrap(sequence.proposals(field: map, endpoints: endpoints, walkable: nil, rooms: nil).first)
        XCTAssertEqual(first.x, 1095, accuracy: 0.01)
        XCTAssertEqual(first.y, 50, accuracy: 0.01)
        XCTAssertEqual(first, proposal.position)
        XCTAssertEqual(proposal.candidate.endpoint, end)
        XCTAssertEqual(sequence.searchIndex, 1)
    }

    func testUnmappedTailCannotConfirmCachedWinnerOrVetoAnotherFix() {
        let map = field(), endpoints = [end, other]
        var sequence = observations(from: map)
        sequence.collectRanking = true
        XCTAssertTrue(sequence.agrees(with: end, field: map, endpoints: endpoints, walkable: nil, rooms: nil))
        sequence.observe(delta: Point2(-78, 0), feature: nil)
        // The projected winner is in a map hole. There is no fresh evidence for either decision.
        XCTAssertNil(map.sample(at: Point2(1050, 128)))
        XCTAssertFalse(sequence.agrees(with: end, field: map, endpoints: endpoints, walkable: nil, rooms: nil))
        XCTAssertTrue(sequence.agrees(with: other, field: map, endpoints: endpoints,
                                      walkable: nil, rooms: nil, allowUnavailable: true))
        XCTAssertTrue(sequence.proposals(field: map, endpoints: endpoints, walkable: nil, rooms: nil).isEmpty)
        let points = sequence.diagnostics(field: map, endpoints: endpoints, walkable: nil, rooms: nil)
        XCTAssertFalse(points.contains { $0.y < 200 })
        XCTAssertEqual(sequence.searchIndex, 1)
    }

    func testCachedAliasesCannotProjectAcrossAnObstacleToAnotherWalkableCell() {
        let map = field(alias: true), endpoints = [end, other]
        let walkable = WalkableMap(floor: [
            [Point2(0, 0), Point2(1075, 0), Point2(1075, 700), Point2(0, 700)],
            [Point2(1100, 0), Point2(1400, 0), Point2(1400, 700), Point2(1100, 700)]
        ], obstacles: [], widthCm: 1400, heightCm: 700)
        var sequence = observations(from: map)
        sequence.collectRanking = true
        XCTAssertEqual(sequence.diagnostics(field: map, endpoints: endpoints, walkable: walkable, rooms: nil).count, 2)
        sequence.observe(delta: Point2(0, 70), feature: nil)
        XCTAssertTrue(walkable.isWalkable(Point2(1120, 50)))
        XCTAssertTrue(sequence.diagnostics(field: map, endpoints: endpoints, walkable: walkable, rooms: nil).isEmpty)
        XCTAssertTrue(sequence.proposals(field: map, endpoints: endpoints, walkable: walkable, rooms: nil).isEmpty)
        XCTAssertEqual(sequence.searchIndex, 1)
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
        let cells: [MagneticFeature?] = (0..<64).map { (index: Int) -> MagneticFeature? in
            let verticalStep: Int = (index * 13) % 17
            let horizontalStep: Int = (index * 7) % 11
            let vertical: Double = 27.0 + Double(verticalStep)
            let horizontal: Double = 18.0 + Double(horizontalStep)
            return MagneticFeature(total: 50, vertical: vertical, horizontal: horizontal)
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

    func testGlobalResetControlMatchesHandoffBeforeTheFirstSequence() {
        var handoffConfig = MagneticConfig()
        handoffConfig.coldSequenceHandoff = true
        handoffConfig.coldStartParticleCount = 120
        var controlConfig = handoffConfig
        controlConfig.coldSequenceHandoff = false
        controlConfig.coldSequenceGlobalResetControl = true
        let handoff = MagneticLocalizer(field: field(), config: handoffConfig, seed: 22)
        let control = MagneticLocalizer(field: field(), config: controlConfig, seed: 22)
        for localizer in [handoff, control] {
            localizer.reset(start: end, spreadCm: 0)
            localizer.declareLost()
            XCTAssertFalse(localizer.startedFromPrior)
            XCTAssertFalse(localizer.isConverged)
            XCTAssertEqual(localizer.searchPathCm, 0)
        }
        XCTAssertEqual(control.headingBiasHistogram(), handoff.headingBiasHistogram())
        XCTAssertEqual(control.weightedSpread().mean, handoff.weightedSpread().mean)
        XCTAssertEqual(control.weightedSpread().spreadCm, handoff.weightedSpread().spreadCm)
    }

    func testSearchDiagnosticsStayMonotonicAcrossResetAndCacheRepeatedQueries() {
        let map = field()
        var sequence = observations(from: map)
        sequence.collectRanking = true
        sequence.allowCoarseToFine = true
        XCTAssertEqual(sequence.retrievalStatus, .waiting)
        for _ in 0..<2 {
            _ = sequence.proposals(field: map, endpoints: [end, other], walkable: nil, rooms: nil)
            XCTAssertEqual(sequence.retrievalMethod, .exhaustive)
            XCTAssertEqual(sequence.searchedPoses, 144)
            XCTAssertEqual(sequence.searchIndex, 1)
            XCTAssertNotNil(sequence.searchElapsedMs)
        }
        sequence.reset()
        XCTAssertEqual(sequence.searchIndex, 1)
        XCTAssertNil(sequence.searchElapsedMs)
        XCTAssertEqual(sequence.retrievalStatus, .waiting)
        XCTAssertEqual(sequence.retrievalMethod, .none)
    }

    func testAuditScoresTheLatestObservationWithoutChangingSequenceState() throws {
        let map = field(alias: true)
        var sequence = observations(from: map)
        sequence.exhaustiveEndpointLimit = 1
        let report = try XCTUnwrap(sequence.audit(field: map, endpoints: [end, other], walkable: nil, rooms: nil))
        XCTAssertEqual(report.distanceCm, 800)
        XCTAssertEqual(report.observations, 9)
        XCTAssertEqual(report.mappedEndpoints, [end, other])
        XCTAssertEqual(report.bounded.method, "coarse_to_fine")
        XCTAssertEqual(report.exhaustive.method, "exhaustive")
        XCTAssertEqual(report.bounded.endpoints, report.exhaustive.endpoints)
        XCTAssertEqual(report.bounded.errorsUT, report.exhaustive.errorsUT)
        XCTAssertEqual(report.bounded.topFive, report.exhaustive.topFive)
        XCTAssertEqual(sequence.searchIndex, 0)
        XCTAssertNil(sequence.searchElapsedMs)
        sequence.observe(delta: Point2(0, 45), feature: nil)
        XCTAssertNil(sequence.audit(field: map, endpoints: [end, other], walkable: nil, rooms: nil))
    }

    func testOfflineGeometryScoresTheSameFeaturesAndKeepsTheFlatGateVisible() throws {
        let map = field()
        let positions = (0...8).map { Point2(250 + Double($0) * 100, 50) }
        let samples = try positions.enumerated().map { i, mapped -> SequenceRetrievalAudit.Sample in
            let magnetic = try XCTUnwrap(map.sample(at: mapped)).mean
            return .init(position: Point2(0, Double(i) * 100), distanceCm: Double(i) * 100,
                         vertical: magnetic.vertical + 13, horizontal: magnetic.horizontal - 9,
                         motionMs: Int64(i * 500 + 100), magneticMs: Int64(i * 500 + 80))
        }
        let flat = samples.map {
            SequenceRetrievalAudit.Sample(position: $0.position, distanceCm: $0.distanceCm,
                                          vertical: 30, horizontal: 26, motionMs: $0.motionMs, magneticMs: $0.magneticMs)
        }
        let request = SequenceGeometryAudit.Request(windows: [
            .init(id: "signal", samples: samples, reference: positions,
                  referenceInPDRFrame: samples.map(\.position), alignedPDR: positions),
            .init(id: "flat", samples: flat, reference: positions,
                  referenceInPDRFrame: flat.map(\.position), alignedPDR: positions)
        ])
        let results = try SequenceGeometryAudit.evaluate(request, field: map, walkable: nil, rooms: nil)
        XCTAssertTrue(results[0].passesVariationGate)
        XCTAssertEqual(results[0].nativeReference.supportedSamples, positions.count)
        XCTAssertTrue(results[0].nativeReference.feasible)
        XCTAssertEqual(try XCTUnwrap(results[0].nativeReference.centeredErrorUT), 0, accuracy: 0.001)
        XCTAssertEqual(results[0].pdr.topFive.first, end)
        XCTAssertEqual(results[0].referenceShape.topFive.first, end)
        XCTAssertEqual(results[0].referenceShapeMapFrame.topFive.first, end)
        XCTAssertEqual(results[0].referenceShape.errorsUT, results[0].pdr.errorsUT)
        XCTAssertFalse(results[1].passesVariationGate)
        XCTAssertGreaterThan(results[1].pdr.poses, 0)
        XCTAssertEqual(results[1].pdr.poses, results[1].referenceShape.poses)
    }

    func testAuditFieldExportRetainsOriginalFeaturePrecision() throws {
        let feature = MagneticFeature(total: 48.123456789, vertical: 31.765432189, horizontal: 29.012345678)
        let map = MagneticFieldMap(widthCm: 100, heightCm: 100, cellCm: 100, cells: [feature], sigmas: [feature])
        let defaultCells = try XCTUnwrap(map.jsonObject()["cells"] as? [[Double]])
        XCTAssertEqual(defaultCells.first, [48.123, 31.765, 29.012])
        let auditCells = try XCTUnwrap(SequenceGeometryAudit.fieldObject(map)["cells"] as? [[Double]])
        XCTAssertEqual(auditCells.first, [feature.total, feature.vertical, feature.horizontal])
    }

    func testOffsetAuditScoresBothLossesOnTheSameFeasiblePoses() throws {
        let original = field(alias: true)
        let cells = original.cells.enumerated().map { index, value in
            index / original.cols == 6 ? value.map { $0 + MagneticFeature(total: 0, vertical: 12, horizontal: -8) } : value
        }
        let map = MagneticFieldMap(widthCm: original.widthCm, heightCm: original.heightCm, cellCm: original.cellCm,
                                   cells: cells, sigmas: original.sigmas)
        let samples = try (0...8).map { i -> SequenceRetrievalAudit.Sample in
            let feature = try XCTUnwrap(original.sample(at: Point2(250 + Double(i) * 100, 50))).mean
            return .init(position: Point2(0, Double(i) * 100), distanceCm: Double(i) * 100, vertical: feature.vertical,
                         horizontal: feature.horizontal, motionMs: Int64(i * 500 + 100), magneticMs: Int64(i * 500 + 80))
        }
        let request = SequenceOffsetAudit.Request(tauVerticalUT: 5, tauHorizontalUT: 5,
                                                  windows: [.init(id: "aliases", samples: samples)])
        let result = try XCTUnwrap(SequenceOffsetAudit.evaluate(request, field: map, walkable: nil).first)
        XCTAssertTrue(result.passesVariationGate)
        XCTAssertGreaterThan(result.feasiblePoses, 0)
        XCTAssertEqual(result.centered.endpoints, result.shrinkage.endpoints)
        XCTAssertEqual(result.centered.poses, result.shrinkage.poses)
        XCTAssertEqual(result.centered.errorsUT.map { $0 == nil }, result.shrinkage.errorsUT.map { $0 == nil })
        let trueIndex = try XCTUnwrap(result.centered.endpoints.firstIndex(of: end))
        let aliasIndex = try XCTUnwrap(result.centered.endpoints.firstIndex(of: other))
        XCTAssertEqual(try XCTUnwrap(result.centered.errorsUT[trueIndex]), 0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(result.centered.errorsUT[aliasIndex]), 0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(result.shrinkage.errorsUT[trueIndex]), 0, accuracy: 0.001)
        XCTAssertGreaterThan(try XCTUnwrap(result.shrinkage.errorsUT[aliasIndex]), 3)
        XCTAssertEqual(result.shrinkage.topFive.first, end)
    }

    func testAuditMinimumDistanceStillCapturesFlatFirstReadyWindow() throws {
        let map = field()
        let localizer = MagneticLocalizer(field: map)
        localizer.coldSequenceDiagnostics = true
        let flat = MagneticFeature(total: 50, vertical: 25, horizontal: 26)
        for i in 0...8 {
            localizer.step(delta: Point2(i == 0 ? 0 : 100, 0), feature: flat)
        }
        XCTAssertNotNil(localizer.sequenceAudit())
        XCTAssertNil(localizer.sequenceAudit(minimumDistanceCm: 900))
        localizer.step(delta: Point2(100, 0), feature: flat)
        let first = try XCTUnwrap(localizer.sequenceAudit(minimumDistanceCm: 900))
        XCTAssertEqual(first.distanceCm, 900)
        XCTAssertEqual(first.exhaustive.poses, 0)
    }

    func testBoundedLargeMapRetrievalRecallsTwoRemoteAliasesComparedWithExhaustive() {
        compareLargeMapRetrieval(cellOffset: 0, heading: 0)
    }

    func testBoundedLargeMapRetrievalRecallsOffGridEndpointAndHeading() {
        compareLargeMapRetrieval(cellOffset: 1, heading: .pi / 12)
    }

    private func compareLargeMapRetrieval(cellOffset: Int, heading: Double) {
        let side = 80
        let flat = MagneticFeature(total: 50, vertical: 30, horizontal: 26)
        let sigma = MagneticFeature(total: 1, vertical: 1, horizontal: 1)
        var cells = Array<MagneticFeature?>(repeating: flat, count: side * side)
        let signal = [0.0, 4, -4, 9, 0, -7, 8, -6, 3]
        let paths = [(x: 4 + cellOffset, y: 10 + cellOffset), (x: 60 + cellOffset, y: 70 + cellOffset)]
        for path in paths {
            for (offset, value) in signal.enumerated() {
                cells[path.y * side + path.x + offset] = MagneticFeature(
                    total: 50, vertical: 30 + value, horizontal: 26 + signal[signal.count - offset - 1])
            }
        }
        let map = MagneticFieldMap(widthCm: 8000, heightCm: 8000, cellCm: 100, cells: cells,
                                   sigmas: Array(repeating: sigma, count: cells.count))
        let endpoints = cells.indices.map { Point2(Double($0 % side) * 100 + 50, Double($0 / side) * 100 + 50) }
        var window = ColdMagneticSequence()
        window.collectRanking = true
        for offset in signal.indices {
            let feature = cells[paths[0].y * side + paths[0].x + offset]
            let delta = Point2(cos(heading) * 100, -sin(heading) * 100)
            window.observe(delta: offset == 0 ? .zero : delta, feature: feature)
        }
        let aliases = paths.map { Point2(Double($0.x + 8) * 100 + 50, Double($0.y) * 100 + 50) }
        var legacy = window
        XCTAssertTrue(legacy.proposals(field: map, endpoints: endpoints, walkable: nil, rooms: nil).isEmpty)
        XCTAssertEqual(legacy.retrievalStatus, .budgetBlocked)
        XCTAssertEqual(legacy.searchedPoses, 0)

        var coarse = window
        coarse.allowCoarseToFine = true
        let approximated = coarse.proposals(field: map, endpoints: endpoints, walkable: nil, rooms: nil)
        XCTAssertEqual(coarse.retrievalMethod, .coarseToFine)
        XCTAssertEqual(coarse.retrievalStatus, .ranked)
        XCTAssertLessThanOrEqual(coarse.searchedPoses, 216_000)
        XCTAssertFalse(coarse.agrees(with: aliases[0], field: map, endpoints: endpoints, walkable: nil, rooms: nil))

        var exhaustive = window
        exhaustive.exhaustiveEndpointLimit = endpoints.count
        let reference = exhaustive.proposals(field: map, endpoints: endpoints, walkable: nil, rooms: nil)
        XCTAssertEqual(exhaustive.retrievalMethod, .exhaustive)
        for alias in aliases {
            let exact = reference.first { $0.candidate.endpoint == alias }?.candidate.errorUT
            let approximate = approximated.first { $0.candidate.endpoint == alias }?.candidate.errorUT
            XCTAssertNotNil(exact)
            XCTAssertEqual(approximate, exact)
        }
    }
}
