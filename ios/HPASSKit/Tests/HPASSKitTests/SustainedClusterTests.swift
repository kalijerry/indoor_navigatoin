import XCTest
@testable import HPASSKit

final class SustainedClusterTests: XCTestCase {
    private let sample = MagneticFeature(total: 48, vertical: -32, horizontal: 36)

    private func localizer(wall: Bool = false, updateCm: Double = 50) -> MagneticLocalizer {
        // MagneticFieldMap.sample requires both a mean and a sigma for each populated cell.
        let sigma = MagneticFeature(total: 2, vertical: 2, horizontal: 2)
        let field = MagneticFieldMap(widthCm: 1200, heightCm: 2400, cellCm: 50,
                                     cells: Array(repeating: sample, count: 24 * 48),
                                     sigmas: Array(repeating: sigma, count: 24 * 48))
        let floor = [Point2(0, 0), Point2(1200, 0), Point2(1200, 2400), Point2(0, 2400)]
        let walls = wall ? [MapRect(center: Point2(550, 1200), width: 2400, thickness: 50, rotationDeg: 90)] : []
        let walk = WalkableMap(units: [MapUnit(id: "floor", polygon: floor)], doors: [], walls: walls,
                               obstacles: [], widthCm: 1200, heightCm: 2400)
        var c = MagneticConfig()
        c.particleCount = 100
        c.coldStartParticleCount = 100
        c.updateDistanceCm = updateCm
        c.sustainedClusterEvidence = true
        // Let a 59:41 posterior pass the legacy confidence check, but not the 1.5× lead.
        c.convergedConfidence = 0.55
        c.uniformHeadingWhenUnknown = false
        c.initialHeadingBiasSigmaDeg = 0
        c.headingBiasWalkDegPerM = 0
        c.initialScaleSigma = 0
        c.scaleWalkPerM = 0
        c.positionNoiseFraction = 0
        c.positionNoiseFloorCm = 0
        c.resampleThreshold = 0
        c.jumpConfirmUpdates = 4
        return MagneticLocalizer(field: field, walkable: walk, config: c, seed: 10)
    }

    func testColdLockNeedsSameWinnerMarginFreshUpdatesAndWalkedDistance() {
        let l = localizer(updateCm: 25)
        l.reset(start: nil)
        var y = 225.0
        func tick(left: Int, fresh: Bool = true) -> MagneticEstimate {
            l.setParticleCloudForTesting { Point2($0 < left ? 275 : 825, y) }
            y += 25
            return l.step(delta: Point2(0, 25), feature: sample, magneticReadingFresh: fresh)
        }
        for i in 0..<8 {
            let e = tick(left: i.isMultiple(of: 2) ? 80 : 20)
            XCTAssertEqual(e.position.x, i.isMultiple(of: 2) ? 275 : 825, accuracy: 1e-6)
            XCTAssertFalse(e.converged)
        }
        for _ in 0..<8 {
            let e = tick(left: 59)
            XCTAssertGreaterThan(e.confidence, l.config.convergedConfidence)
            XCTAssertFalse(e.converged, "势均力敌不能首锁")
        }
        for _ in 0..<8 { XCTAssertFalse(tick(left: 80, fresh: false).converged, "旧读数不能累积证据") }
        for _ in 0..<4 { XCTAssertFalse(tick(left: 63).converged, "更新够了、路程还不够") }
        XCTAssertTrue(tick(left: 63).converged, "优势刚超过 1.5 倍，且距首次合格更新已走 1 m")
    }

    func testColdLockRequiresThreeFreshUpdatesEvenAfterWalkingFarEnough() {
        let l = localizer(updateCm: 100)
        l.reset(start: nil)
        var y = 225.0
        func tick(trust: Double = 1) -> MagneticEstimate {
            l.setParticleCloudForTesting { Point2($0 < 80 ? 275 : 825, y) }
            y += 100
            return l.step(delta: Point2(0, 100), feature: sample, trust: trust)
        }
        // New but weak samples build the consistency streak without confirming a lock.
        // A replayed sample now skips the entire update, including that streak.
        for _ in 0..<4 { XCTAssertFalse(tick(trust: 0.25).converged) }
        XCTAssertFalse(tick().converged)
        XCTAssertFalse(tick().converged, "已走 1 m，但只有两次合格更新")
        XCTAssertTrue(tick().converged)
    }

    func testRejectedFarClusterStillAllowsLocalCorrection() {
        let l = localizer(wall: true)
        l.reset(start: Point2(275, 225), spreadCm: 0)
        l.setParticleCloudForTesting { Point2($0 < 25 ? 445 : 825, 225) }

        let e = l.step(delta: Point2(0, 50), feature: sample)
        XCTAssertTrue(e.converged)
        XCTAssertEqual(e.position.x, 445, accuracy: 1e-6)
        XCTAssertEqual(e.position.y, 275, accuracy: 1e-6)
        XCTAssertGreaterThan(e.confidence, l.effectiveLostConfidence)
        XCTAssertNil(e.positionChange)
    }

    /// 25% 留在发布锚点，75% 在墙另一侧 5.5 m 处。全云均值距锚点约 4.125 m，
    /// 旧全云 RMS 约 4.76 m，虽已覆盖均值，却不足以覆盖最重簇。不能靠挪动锚点来通过。
    func testReportedUncertaintyCoversPersistentCloudDisagreement() throws {
        let l = localizer(wall: true)
        l.config.honestUncertainty = true
        l.includeDisplayUncertainty = true
        l.config.reportScaleSigma = 0
        l.config.corridorHeadingWeight = 0 // 隔离不确定度：两簇权重只由这个固定后验决定。
        l.reset(start: Point2(275, 225), spreadCm: 0)
        l.setParticleCloudForTesting { Point2($0 < 25 ? 275 : 825, 225) }

        for tick in 1...4 {
            // 交替开关诊断：不写 track 时也必须使用同一下限。
            let recording = tick.isMultiple(of: 2)
            let e = l.step(delta: Point2(0, 50), feature: sample, recordDiagnostics: recording)
            XCTAssertEqual(e.updates, tick)
            XCTAssertTrue(e.converged)
            XCTAssertEqual(e.position.x, 275, accuracy: 1e-6)
            XCTAssertEqual(e.position.y, 225 + 50 * Double(tick), accuracy: 1e-6)
            let gap = e.position.distance(to: l.particleMean)
            XCTAssertGreaterThan(gap, 400)
            XCTAssertEqual(e.uncertaintyCm, 550 * sqrt(0.75), accuracy: 1e-6) // main: RMS, not the far mode
            XCTAssertEqual(e.reportedUncertaintyCm, 550, accuracy: 1e-6)
            XCTAssertEqual(l.estimate().uncertaintyCm, e.uncertaintyCm, accuracy: 1e-6)
            XCTAssertEqual(l.estimate().reportedUncertaintyCm, e.reportedUncertaintyCm, accuracy: 1e-6)
            // The two values straddle the default 500 cm reliable/degraded threshold.
            var classifier = FixQualityClassifier()
            let fix = LocalizationFix.from(e, timestampMs: Int64(tick), pdrHeadingRad: nil, classifier: &classifier)
            XCTAssertEqual(fix.uncertaintyCm, e.uncertaintyCm)
            XCTAssertEqual(fix.quality, .reliable)
            if recording {
                let d = try XCTUnwrap(e.publicationEvidence)
                XCTAssertEqual(d.clusterGate, "path")
                XCTAssertEqual(d.anchorMeanCm, gap, accuracy: 1e-6)
                XCTAssertEqual(d.anchorBestCm, 550, accuracy: 1e-6)
                XCTAssertEqual(d.bestMass, 0.75, accuracy: 1e-6)
                XCTAssertEqual(try XCTUnwrap(d.bestMappedShare), 1, accuracy: 1e-6)
            } else {
                XCTAssertNil(e.publicationEvidence)
            }
        }
        // 两簇重新一致后，下限随分歧消退；纯预测不能沿用上一拍的拒因。
        let anchor = l.estimate().position
        l.setParticleCloudForTesting { _ in anchor }
        let aligned = l.step(delta: .zero, feature: nil, recordDiagnostics: true)
        XCTAssertEqual(aligned.uncertaintyCm, 0, accuracy: 1e-6)
        XCTAssertEqual(aligned.reportedUncertaintyCm, 0, accuracy: 1e-6)
        XCTAssertEqual(aligned.publicationEvidence?.clusterGate, "no_update")
    }

    func testRecordingDiagnosticsPreservesRadioAssistedEstimateSequence() {
        let plain = localizer(), recording = localizer() // same seed
        for loc in [plain, recording] {
            loc.config.honestUncertainty = true
            loc.config.positionNoiseFloorCm = 2 // a consumed RNG draw must show up on the next step
            loc.reset(start: nil)
            loc.setParticleCloudForTesting { Point2($0 < 75 ? 275 : 825, 225) }
            loc.applyTagRanges([(Point2(275, 225), 150), (Point2(300, 250), 180)], injectFraction: 0.2)
        }
        var sawSearch = false, sawLock = false
        for tick in 0..<24 {
            let feature: MagneticFeature? = tick.isMultiple(of: 3) ? nil : sample
            let d = Point2(0, 25)
            let a = plain.step(delta: d, feature: feature)
            let b = recording.step(delta: d, feature: feature, recordDiagnostics: true)
            XCTAssertNil(a.publicationEvidence)
            XCTAssertNotNil(b.publicationEvidence)
            XCTAssertEqual(a.position.x.bitPattern, b.position.x.bitPattern, "tick \(tick)")
            XCTAssertEqual(a.position.y.bitPattern, b.position.y.bitPattern, "tick \(tick)")
            XCTAssertEqual(a.uncertaintyCm.bitPattern, b.uncertaintyCm.bitPattern, "tick \(tick)")
            XCTAssertEqual(a.converged, b.converged, "tick \(tick)")
            sawSearch = sawSearch || !a.converged
            sawLock = sawLock || a.converged
        }
        XCTAssertTrue(sawSearch && sawLock)
    }

    func testOrdinarySwitchCannotCrossWallEvenWithSustainedEvidence() {
        for hasWall in [true, false] {
            let l = localizer(wall: hasWall)
            l.reset(start: Point2(275, 225), spreadCm: 0)
            var y = 225.0
            func tick(fresh: Bool = true) -> MagneticEstimate {
                l.setParticleCloudForTesting { Point2($0 < 5 ? 275 : 825, y) }
                y += 50
                return l.step(delta: Point2(0, 50), feature: sample, magneticReadingFresh: fresh)
            }
            for fresh in [true, true, false, true, true, true] {
                let e = tick(fresh: fresh)
                XCTAssertTrue(e.converged)
                XCTAssertEqual(e.position.x, 275, accuracy: 1e-6, "跨 3 m 后即使旧簇很弱，也不能用三次观测走捷径")
                XCTAssertNil(e.positionChange)
            }
            let confirmed = tick()
            if hasWall {
                XCTAssertNil(confirmed.positionChange)
                XCTAssertGreaterThanOrEqual(confirmed.uncertaintyCm, l.config.lostUncertaintyCm)
                for _ in 0..<6 {
                    let e = tick()
                    XCTAssertTrue(e.converged)
                    XCTAssertEqual(e.position.x, 275, accuracy: 1e-6)
                    XCTAssertNil(e.positionChange)
                }
            } else {
                XCTAssertEqual(confirmed.position.x, 825, accuracy: 1e-6)
                XCTAssertEqual(confirmed.positionChange, .clusterSwitch)
            }
        }
    }

    func testColdLockCannotCommitCentroidInsideWall() throws {
        let l = localizer(wall: true)
        let walk = try XCTUnwrap(l.walkable)
        l.config.correlatedLikelihood = .exploratory
        l.reset(start: nil)
        for i in 0..<6 {
            let y = 225.0 + 50 * Double(i)
            XCTAssertTrue(walk.isWalkable(Point2(450, y)) && walk.isWalkable(Point2(650, y)))
            l.setParticleCloudForTesting { Point2($0 < 50 ? 450 : 650, y) }
            let e = l.step(delta: Point2(0, 50), feature: sample)
            XCTAssertFalse(walk.isWalkable(e.position))
            XCTAssertFalse(e.converged, "隔墙的两个合法位置不能合成墙内首锁")
        }
        // A legal, persistent winner can still lock without resetting the search.
        for i in 0..<5 {
            l.setParticleCloudForTesting { _ in Point2(450, 525 + Double(i) * 50) }
            l.step(delta: Point2(0, 50), feature: sample)
        }
        XCTAssertTrue(l.isConverged)
        XCTAssertTrue(walk.isWalkable(l.estimate().position))
    }

    func testARepeatedSampleIsMissingForScoringAndMotionStillAdvances() {
        for c1 in [true, false] {
            let held = localizer(), missing = localizer()
            for l in [held, missing] {
                l.config.correlatedLikelihood = c1 ? .exploratory : nil
                l.reset(start: nil)
                l.setParticleCloudForTesting { _ in Point2(275, 225) }
            }
            for i in 0..<8 {
                let fresh = i == 0 || i == 7
                let d = Point2(0, 50)
                let a = held.step(delta: d, feature: sample, magneticReadingFresh: fresh)
                let b = missing.step(delta: d, feature: fresh ? sample : nil)
                XCTAssertEqual(a.updates, b.updates)
                XCTAssertEqual(a.position, b.position)
                XCTAssertEqual(a.position.y, 225 + Double(i + 1) * 50, accuracy: 1e-6)
                XCTAssertEqual(held.lastLogEvidence, missing.lastLogEvidence)
            }
        }
    }

    func testRecoveryRequiresNewSupportedWindowsEvenInTrackingProfile() {
        let l = localizer()
        l.config.trackingAfterColdConvergence = true
        l.config.correlatedLikelihood = .exploratory
        l.reset(start: nil)
        var y = 225.0
        func tick(trust: Double = 1) -> MagneticEstimate {
            l.setParticleCloudForTesting { _ in Point2(275, y) }
            y += 50
            return l.step(delta: Point2(0, 50), feature: sample, trust: trust)
        }
        for _ in 0..<5 { _ = tick() }
        XCTAssertTrue(l.isConverged)
        l.declareLost(local: true)
        for _ in 0..<5 { XCTAssertFalse(tick(trust: 0.25).converged) }
        XCTAssertFalse(tick().converged)
        XCTAssertFalse(tick().converged)
        let recovered = tick()
        XCTAssertTrue(recovered.converged)
        XCTAssertEqual(recovered.positionChange, .recoveryAfterLost)
    }

    func testLossDiscardsPartialObservationWindow() {
        let l = localizer()
        l.config.correlatedLikelihood = .exploratory
        l.reset(start: nil)
        l.step(delta: Point2(0, 25), feature: sample)
        l.declareLost()
        let e = l.step(delta: Point2(0, 50), feature: nil)
        XCTAssertEqual(e.updates, 0)
        XCTAssertFalse(e.converged)
    }

    func testRecoveryCannotLockInMapHoleUsingDistantCoverage() {
        let original = localizer()
        var cells = original.field.cells
        let cols = original.field.cols
        for j in 0..<original.field.rows {
            for i in 0..<10 where j >= 11 { cells[j * cols + i] = nil }
        }
        let map = MagneticFieldMap(widthCm: 1200, heightCm: 2400, cellCm: 50,
                                   cells: cells, sigmas: original.field.sigmas)
        var config = original.config
        config.trackingAfterColdConvergence = true
        config.correlatedLikelihood = .exploratory
        let l = MagneticLocalizer(field: map, walkable: original.walkable, config: config)
        l.reset(start: nil)
        for i in 0..<5 {
            l.setParticleCloudForTesting { _ in Point2(275, 225 + 50 * Double(i)) }
            l.step(delta: Point2(0, 50), feature: sample)
        }
        XCTAssertTrue(l.isConverged)
        l.declareLost(local: true)
        XCTAssertFalse(l.config.zeroConfidenceOffMap)
        for i in 0..<6 {
            l.setParticleCloudForTesting { Point2($0 == 0 ? 925 : 275, 625 + 50 * Double(i)) }
            let e = l.step(delta: Point2(0, 50), feature: sample)
            XCTAssertNil(map.sample(at: e.position))
            XCTAssertGreaterThan(e.confidence, config.convergedConfidence)
            XCTAssertFalse(e.converged)
        }
    }
}
