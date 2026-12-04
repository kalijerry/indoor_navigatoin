import XCTest
@testable import HPASSKit

final class WallMotionTests: XCTestCase {
    private let center = Point2(750, 400)
    private let tangent = Point2(0.8, 0.6)
    private let normal = Point2(-0.6, 0.8)
    private var angle: Double { atan2(tangent.y, tangent.x) * 180 / .pi }
    private let floor = [Point2(0, 0), Point2(1500, 0), Point2(1500, 800), Point2(0, 800)]

    private func motion(wall: MapRect? = nil, furniture: [ShelfRect] = []) -> WalkableMap {
        WalkableMap(units: [MapUnit(id: "R1", category: "room", polygon: floor)], doors: [],
                    walls: wall.map { [$0] } ?? [], obstacles: furniture, widthCm: 1500, heightCm: 800)
    }

    private func localizer(_ walk: WalkableMap, at start: Point2, enabled: Bool = true,
                           oppositeFeature: MagneticFeature? = nil, cornerRecovery: Bool = false,
                           profile: MagneticConfig = MagneticConfig()) -> MagneticLocalizer {
        let f = MagneticFeature(total: 48, vertical: -32, horizontal: 36)
        let sigma = MagneticFeature(total: 2, vertical: 2, horizontal: 2)
        let cells: [MagneticFeature?] = (0..<480).map { $0 < 240 ? (oppositeFeature ?? f) : f }
        let field = MagneticFieldMap(widthCm: 1500, heightCm: 800, cellCm: 50,
            cells: cells, sigmas: Array(repeating: sigma, count: 480))
        var c = profile
        c.wallTangentMotion = enabled
        c.wallCornerRecovery = cornerRecovery
        c.wallStallRecovery = enabled
        c.sustainedClusterEvidence = true
        c.roomConstraints = true
        c.initialHeadingBiasSigmaDeg = 0
        c.headingBiasWalkDegPerM = 0
        c.initialScaleSigma = 0
        c.scaleWalkPerM = 0
        c.positionNoiseFraction = 0
        c.convergedPositionNoiseFraction = 0
        c.positionNoiseFloorCm = 0
        let l = MagneticLocalizer(field: field, walkable: walk, config: c, seed: 5)
        l.reset(start: start, spreadCm: 0)
        return l
    }

    private func checkGlancingMotion(_ walk: WalkableMap, start: Point2, file: StaticString = #filePath, line: UInt = #line) {
        // Intended walk is parallel, but the reported starting location is 50 cm wallward
        // and the remaining heading error brings the raw PDR proposal into the obstacle.
        let drifted = tangent * 62 - normal * 29
        let intendedStart = start + normal * 50
        XCTAssertTrue(walk.wallMotionIsClear(from: intendedStart, to: intendedStart + drifted), file: file, line: line)
        XCTAssertFalse(walk.wallMotionIsClear(from: start, to: start + drifted), file: file, line: line)
        let off = localizer(walk, at: start, enabled: false)
        XCTAssertLessThan(off.step(delta: drifted, feature: nil).position.distance(to: start), 1e-7, file: file, line: line)

        let on = localizer(walk, at: start)
        var previous = start
        for _ in 0..<5 {
            let e = on.step(delta: drifted, feature: nil)
            XCTAssertTrue(e.converged && e.wallMotionConstrained, file: file, line: line)
            XCTAssertGreaterThan((e.position - previous).dot(tangent), 55, file: file, line: line)
            XCTAssertTrue(walk.wallMotionIsClear(from: previous, to: e.position), file: file, line: line)
            XCTAssertGreaterThan((on.particleMean - center).dot(normal), 0, file: file, line: line)
            XCTAssertGreaterThan((e.position - center).dot(normal), 0, file: file, line: line)
            previous = e.position
        }
        XCTAssertGreaterThan(previous.distance(to: start), 250, file: file, line: line)
    }

    func testRotatedWallTracksParallelWithHalfMeterOffset() {
        let walk = motion(wall: MapRect(center: center, width: 1000, thickness: 10, rotationDeg: angle))
        checkGlancingMotion(walk, start: center - tangent * 250 + normal * 44)
    }

    func testHeadOnStallReseedsLocallyAndKeepsReporting() {
        let walk = motion(wall: MapRect(center: center, width: 1150, thickness: 10, rotationDeg: 0))
        let start = Point2(725, 440)
        let l = localizer(walk, at: start)
        l.captureWallHits = true
        for _ in 0..<2 {
            let e = l.step(delta: Point2(0, -60), feature: nil)
            XCTAssertTrue(e.converged)
            XCTAssertLessThan(e.position.distance(to: start), 1e-7)
        }
        let blocked = l.step(delta: Point2(0, -60), feature: nil)
        XCTAssertTrue(blocked.converged)
        XCTAssertNil(blocked.positionChange)
        XCTAssertEqual(l.lostCount, 0)
        XCTAssertEqual(blocked.position, start)
        XCTAssertGreaterThan(l.particleMean.distance(to: start), 0)
        XCTAssertLessThan(l.particleMean.distance(to: start), 100)
        XCTAssertTrue(l.headingBiasesForTesting().allSatisfy { $0 == 0 })
        XCTAssertEqual(l.lastWallMotion?.contact?.approach, .headOn)
        XCTAssertEqual(l.lastWallMotion?.contact?.obstacle, .wall)
        XCTAssertEqual(l.lastWallMotion?.slideAttempted, false)
        XCTAssertEqual(l.lastWallMotion?.lateralAttempted, false)
        // While the probe tries locally, the published path does not tunnel.
        var previous = blocked.position
        for _ in 0..<4 {
            let e = l.step(delta: Point2(0, -60), feature: nil)
            XCTAssertTrue(e.converged)
            XCTAssertTrue(walk.wallMotionIsClear(from: previous, to: e.position))
            previous = e.position
        }
        XCTAssertEqual(l.lostCount, 0)
    }

    func testRepeatedHeadOnContactOffersFlanksButOnlyEvidenceMovesTheReport() {
        // Both ends of this wall have space. There is no unique geometry-only sidestep.
        let walk = motion(wall: MapRect(center: center, width: 50, thickness: 10, rotationDeg: 90))
        let start = Point2(785, 418), delta = Point2(-50, 0)
        let observed = MagneticFeature(total: 90, vertical: -72, horizontal: 60)
        for enabled in [false, true] {
            let l = localizer(walk, at: start, oppositeFeature: observed, cornerRecovery: true)
            l.config.wallFlankProposals = enabled
            l.config.resampleThreshold = 0  // Inspect the proposals, not their resampled offspring.
            for contact in 1...2 {
                let e = l.step(delta: delta, feature: nil)
                XCTAssertEqual(e.position, start)
                XCTAssertTrue(e.converged)
                XCTAssertFalse(e.wallProbeActive)  // Existing 1.5 m recovery hasn't fired.
                XCTAssertNil(e.positionChange)
                let biases = l.headingBiasesForTesting()
                if enabled && contact == 2 {
                    XCTAssertTrue(biases.contains { $0 < -0.3 })
                    XCTAssertTrue(biases.contains { $0 > 0.3 })
                    XCTAssertLessThanOrEqual(biases.filter { $0 != 0 }.count, biases.count / 5)
                } else {
                    XCTAssertTrue(biases.allSatisfy { $0 == 0 })
                }
            }
            // A fresh reading matches only the lower-y flank. The pending distance
            // window can now select it; the following PDR step must clear the wall.
            let fix = l.step(delta: .zero, feature: observed)
            let next = l.step(delta: delta, feature: nil)
            XCTAssertTrue(fix.converged && next.converged)
            XCTAssertTrue(walk.wallMotionIsClear(from: start, to: fix.position))
            XCTAssertTrue(walk.wallMotionIsClear(from: fix.position, to: next.position))
            if enabled {
                XCTAssertLessThan(fix.position.y, 350)
                XCTAssertLessThan(next.position.x, fix.position.x - 40)
            } else {
                XCTAssertEqual(fix.position.distance(to: start), 0, accuracy: 1e-7)
                XCTAssertEqual(next.position.distance(to: start), 0, accuracy: 1e-7)
            }
        }
    }

    func testFlankProposalsCannotCrossASolidWallOrOverrideAnExternalPrior() {
        let start = Point2(785, 418), delta = Point2(-50, 0)
        for (width, external) in [(650.0, false), (50.0, true)] {
            let walk = motion(wall: MapRect(center: center, width: width, thickness: 10, rotationDeg: 90))
            let l = localizer(walk, at: start)
            l.config.wallFlankProposals = true
            if external { l.applyPositionPrior(start, sigmaCm: 50, weight: 1) }
            for _ in 0..<2 {
                XCTAssertEqual(l.step(delta: delta, feature: nil).position, start)
            }
            XCTAssertTrue(l.headingBiasesForTesting().allSatisfy { $0 == 0 })
            XCTAssertEqual(l.particleMean.distance(to: start), 0, accuracy: 1e-7)
        }
    }

    func testHeadOnCornerRecoveryShiftsOnTheSameSideThenResumesForward() {
        // A return leg has the right course but is offset into the wall end.
        let wall = MapRect(center: Point2(850, 400), width: 700, thickness: 10, rotationDeg: 0)
        let walk = motion(wall: wall)
        let start = Point2(540, 435)
        let delta = Point2(0, -60)
        XCTAssertFalse(walk.wallMotionIsClear(from: start, to: start + delta))
        let baseline = localizer(walk, at: start)
        for _ in 0..<3 { XCTAssertEqual(baseline.step(delta: delta, feature: nil).position, start) }

        let l = localizer(walk, at: start, cornerRecovery: true)
        for _ in 0..<2 {
            let e = l.step(delta: delta, feature: nil)
            XCTAssertEqual(e.position, start)
            XCTAssertNil(e.positionChange)
        }
        let corrected = l.step(delta: delta, feature: nil)
        XCTAssertTrue(corrected.converged)
        XCTAssertTrue(corrected.wallProbeActive)
        XCTAssertEqual(corrected.positionChange, .wallStallSidestep)
        XCTAssertEqual(corrected.position.y, start.y, accuracy: 1e-7)
        XCTAssertLessThan(corrected.position.x, 475)
        XCTAssertLessThanOrEqual(corrected.position.distance(to: start), 100)
        XCTAssertTrue(walk.wallMotionIsClear(from: start, to: corrected.position))
        XCTAssertTrue(walk.wallMotionIsClear(from: corrected.position, to: corrected.position + delta * 2.5))
        XCTAssertTrue(l.headingBiasesForTesting().allSatisfy { $0 == 0 })
        let next = l.step(delta: delta, feature: nil)
        XCTAssertTrue(next.converged)
        XCTAssertNil(next.positionChange)
        XCTAssertLessThan(next.position.y, corrected.position.y - 30)
        XCTAssertTrue(walk.wallMotionIsClear(from: corrected.position, to: next.position))
    }

    func testPinnedCloudWalksToUniqueWallEndOneIncrementAtATime() {
        // No particle starts in the continuing lane; the earlier supported-lane
        // rule cannot vote for one. Both trackers see the same 25 cm PDR ticks.
        let walk = motion(wall: MapRect(center: Point2(850, 400), width: 700, thickness: 10, rotationDeg: 0))
        let start = Point2(540, 435), delta = Point2(0, -25)
        XCTAssertFalse(walk.wallMotionIsClear(from: start, to: start + delta))
        let off = localizer(walk, at: start, cornerRecovery: true)
        let on = localizer(walk, at: start, cornerRecovery: true)
        for tracker in [off, on] {
            tracker.config.wallFlankProposals = true
            tracker.config.wallSupportedLaneMotion = true
        }
        on.config.wallCornerPassMotion = true
        var previous = start
        for tick in 1...9 {
            let e = on.step(delta: delta, feature: nil)
            XCTAssertTrue(e.converged)
            XCTAssertNil(e.positionChange)  // No discrete reanchor or pre-emptive teleport.
            XCTAssertLessThanOrEqual(previous.distance(to: e.position), delta.length + 1e-6)
            XCTAssertTrue(walk.wallMotionIsClear(from: previous, to: e.position))
            XCTAssertEqual(on.particleMean.distance(to: e.position), 0, accuracy: 1e-6)
            if tick <= 3 {
                XCTAssertEqual(off.step(delta: delta, feature: nil).position, start)
            }
            if tick <= 2 {
                XCTAssertEqual(e.position, start)
            } else if tick == 3 {
                XCTAssertLessThan(e.position.x, start.x)
                XCTAssertEqual(e.position.y, start.y, accuracy: 1e-6)
                XCTAssertTrue(on.headingBiasesForTesting().allSatisfy { $0 == 0 })
            }
            previous = e.position
        }
        XCTAssertLessThan(previous.x, 475)      // Cleared the end of the hard wall.
        XCTAssertLessThan(previous.y, 400)      // Resumed the original PDR course.
    }

    func testReplaySizedTicksCanFinishAPreviouslyCertifiedAmbiguousCorner() {
        // With 20 cm updates the particle actually lands at x=480, where both
        // inflated wall faces meet. That corner cannot certify a new tangent.
        let walk = motion(wall: MapRect(center: Point2(850, 400), width: 700, thickness: 10, rotationDeg: 0))
        let start = Point2(540, 435), delta = Point2(0, -20)
        XCTAssertFalse(walk.wallMotionIsClear(from: start, to: start + delta))
        XCTAssertEqual(walk.wallMotionContact(from: start, toward: start + delta, intended: delta).approach, .headOn)
        let corner = Point2(480, 435)
        let contact = walk.wallMotionContact(from: corner, toward: corner + delta, intended: delta)
        XCTAssertEqual(contact.obstacle, .wall)
        XCTAssertEqual(contact.approach, .unknown)

        let off = localizer(walk, at: start, cornerRecovery: true)
        let l = localizer(walk, at: start, cornerRecovery: true)
        for tracker in [off, l] {
            tracker.config.wallFlankProposals = false
            tracker.config.wallSupportedLaneMotion = false
        }
        l.config.wallCornerPassMotion = true
        var previous = start
        for tick in 1...12 {
            let e = l.step(delta: delta, feature: nil)
            XCTAssertNil(e.positionChange)
            XCTAssertTrue(walk.wallMotionIsClear(from: previous, to: e.position))
            XCTAssertLessThanOrEqual(previous.distance(to: e.position), delta.length + 1e-6)
            if tick <= 5 { XCTAssertEqual(off.step(delta: delta, feature: nil).position, start) }
            if tick <= 3 { XCTAssertEqual(e.position, start) }
            if tick == 6 { XCTAssertEqual(e.position.distance(to: corner), 0, accuracy: 1e-6) }
            previous = e.position
        }
        XCTAssertLessThan(previous.x, 475)
        XCTAssertLessThan(previous.y, 400)
        XCTAssertEqual(l.particleMean.distance(to: previous), 0, accuracy: 1e-6)
    }

    func testCornerPassNeedsOneReachableEndAndNoExternalPrior() {
        let start = Point2(540, 435), delta = Point2(0, -25)
        let solid = MapRect(center: Point2(start.x, 400), width: 700, thickness: 10, rotationDeg: 0)
        let twoEnds = MapRect(center: Point2(start.x, 400), width: 50, thickness: 10, rotationDeg: 0)
        let oneEnd = MapRect(center: Point2(850, 400), width: 700, thickness: 10, rotationDeg: 0)
        for (wall, external) in [(solid, false), (twoEnds, false), (oneEnd, true)] {
            let walk = motion(wall: wall)
            let l = localizer(walk, at: start, cornerRecovery: true)
            l.config.wallCornerPassMotion = true
            if external { l.applyPositionPrior(start, sigmaCm: 50, weight: 1) }
            for _ in 0..<4 {
                let e = l.step(delta: delta, feature: nil)
                XCTAssertEqual(e.position, start)
                XCTAssertNil(e.positionChange)
                XCTAssertEqual(l.particleMean.distance(to: start), 0, accuracy: 1e-6)
            }
        }
    }

    func testCornerPassKeepsCollisionOddsAgainstAClearStride() {
        let walk = motion(wall: MapRect(center: Point2(850, 400), width: 700, thickness: 10, rotationDeg: 0))
        let start = Point2(540, 435), delta = Point2(0, -25)
        let l = localizer(walk, at: start)
        l.config.wallCornerPassMotion = true
        for _ in 0..<2 { _ = l.step(delta: delta, feature: nil) }

        // Introduce an equally likely, unobstructed lane after arming. Only the
        // blocked half spends this tick moving sideways; it must not gain odds.
        l.setParticleCloudForTesting { $0.isMultiple(of: 2) ? start : Point2(430, 435) }
        _ = l.step(delta: delta, feature: nil)
        let odds = exp(l.config.blockedPenalty)
        XCTAssertEqual(l.particleMean.x, (515 * odds + 430) / (1 + odds), accuracy: 1e-6)
        XCTAssertEqual(l.particleMean.y, (435 * odds + 410) / (1 + odds), accuracy: 1e-6)
    }

    func testTurnAwayFromCertifiedCornerResumesOrdinaryPDR() {
        let walk = motion(wall: MapRect(center: Point2(850, 400), width: 700, thickness: 10, rotationDeg: 0))
        let start = Point2(540, 435), delta = Point2(0, -25)
        let l = localizer(walk, at: start, cornerRecovery: true)
        l.config.wallCornerPassMotion = true
        for _ in 0..<2 { XCTAssertEqual(l.step(delta: delta, feature: nil).position, start) }
        let partial = l.step(delta: delta, feature: nil).position
        XCTAssertLessThan(partial.x, start.x)
        let away = Point2(0, 25)
        let turned = l.step(delta: away, feature: nil)
        XCTAssertEqual(turned.position.distance(to: partial + away), 0, accuracy: 1e-6)
        XCTAssertTrue(walk.wallMotionIsClear(from: partial, to: turned.position))
    }

    // Flat magnetics, exact PDR. Both lanes can take the first step, but only
    // the left lane can continue past the end of the wall on the following step.
    private func twoLaneTracker(_ walk: WalkableMap, enabled: Bool) -> MagneticLocalizer {
        let l = localizer(walk, at: Point2(487.5, 510))
        l.config.wallClearancePrior = enabled
        l.config.resampleThreshold = 0
        l.setParticleCloudForTesting { Point2($0.isMultiple(of: 2) ? 387.5 : 587.5, 510) }
        return l
    }

    func testClearanceCanKeepTheReportedAnchorInTheContinuingLane() {
        let walk = motion(wall: MapRect(center: Point2(850, 400), width: 700, thickness: 10, rotationDeg: 0))
        let uniform = MagneticFeature(total: 48, vertical: -32, horizontal: 36)
        for (enabled, gated) in [(false, true), (true, false), (true, true)] {
            let l = twoLaneTracker(walk, enabled: enabled)
            l.config.courseGatedWallClearance = gated
            let first = l.step(delta: Point2(0, -70), feature: uniform)
            let next = l.step(delta: Point2(0, -60), feature: nil)
            XCTAssertTrue(first.converged && next.converged)
            XCTAssertNil(next.positionChange)
            XCTAssertTrue(walk.wallMotionIsClear(from: first.position, to: next.position))
            if enabled {
                XCTAssertLessThan(first.position.x, 475)
                XCTAssertLessThan(next.position.y, first.position.y - 55)
            } else {
                XCTAssertEqual(first.position.x, 487.5, accuracy: 1e-7)
                XCTAssertLessThan(next.position.distance(to: first.position), 1e-7)
            }
        }
    }

    func testHeadOnReportCanFollowTheAlreadyMovingLaneWithoutChangingParticles() {
        let walk = motion(wall: MapRect(center: Point2(850, 400), width: 700, thickness: 10, rotationDeg: 0))
        let off = twoLaneTracker(walk, enabled: false), on = twoLaneTracker(walk, enabled: false)
        on.config.wallSupportedLaneMotion = true
        off.captureWallHits = true
        on.captureWallHits = true
        // Both lanes take this legal approach; the new branch must not favour either.
        let first = off.step(delta: Point2(0, -70), feature: nil)
        XCTAssertEqual(on.step(delta: Point2(0, -70), feature: nil).position, first.position)
        let step = Point2(0, -60)
        let blocked = off.step(delta: step, feature: nil)
        let side = on.step(delta: step, feature: nil)
        XCTAssertEqual(off.lastWallMotion?.lateralAttempted, false)
        XCTAssertEqual(on.lastWallMotion?.lateralAttempted, true)
        XCTAssertEqual(blocked.position.distance(to: first.position), 0, accuracy: 1e-7)
        XCTAssertEqual(on.particleMean.distance(to: off.particleMean), 0, accuracy: 1e-7)
        XCTAssertTrue(side.converged)
        XCTAssertLessThan(side.position.x, first.position.x - 25)
        XCTAssertEqual(side.position.y, first.position.y, accuracy: 1e-7)
        XCTAssertLessThanOrEqual(side.position.distance(to: first.position), step.length + 1e-7)
        XCTAssertTrue(walk.wallMotionIsClear(from: first.position, to: side.position))
        let next = on.step(delta: step, feature: nil)
        XCTAssertTrue(next.converged)
        XCTAssertLessThan(next.position.y, side.position.y - 50)
        XCTAssertTrue(walk.wallMotionIsClear(from: side.position, to: next.position))
    }

    func testAFreeStrideBehindTheContactDoesNotSupportRoundingTheWallEnd() {
        let walk = motion(wall: MapRect(center: Point2(850, 400), width: 700, thickness: 10, rotationDeg: 0))
        let start = Point2(510, 440), behind = Point2(445, 495), step = Point2(0, -60)
        XCTAssertFalse(walk.wallMotionIsClear(from: start, to: start + step))
        XCTAssertTrue(walk.wallMotionIsClear(from: behind, to: behind + step))
        // At the movers' new depth the anchor's own lane is still free.
        XCTAssertTrue(walk.wallMotionIsClear(from: start, to: Point2(start.x, behind.y + step.y)))
        let l = localizer(walk, at: start)
        l.config.wallSupportedLaneMotion = true
        l.setParticleCloudForTesting { _ in behind }
        let e = l.step(delta: step, feature: nil)
        XCTAssertTrue(e.converged)
        XCTAssertEqual(e.position.distance(to: start), 0, accuracy: 1e-7)
        XCTAssertEqual(l.particleMean.distance(to: behind + step), 0, accuracy: 1e-7)
    }

    func testHeadOnLaneMotionRequiresDominantLocalSupportBeforeCollisionPenalties() {
        let start = Point2(750, 440), step = Point2(0, -60)
        let walk = motion(wall: MapRect(center: center, width: 50, thickness: 10, rotationDeg: 0))
        XCTAssertFalse(walk.wallMotionIsClear(from: start, to: start + step))
        let left = start + Point2(-75, 0), right = start + Point2(75, 0)
        for p in [left, right] { XCTAssertTrue(walk.wallMotionIsClear(from: p, to: p + step)) }
        let distant = start + Point2(400, 0)
        for remainder in [right, start, distant] {
            let l = localizer(walk, at: start)
            l.config.wallSupportedLaneMotion = true
            l.setParticleCloudForTesting { i in
                // A tie; a 5% flank that dominates only after collisions;
                // or a unanimous nearby flank accounting for only 5% globally.
                let period = remainder == right ? 2 : 20
                return i.isMultiple(of: period) ? left : remainder
            }
            let e = l.step(delta: step, feature: nil)
            XCTAssertTrue(e.converged)
            XCTAssertEqual(e.position.distance(to: start), 0, accuracy: 1e-7)
        }
    }

    func testHeadOnLaneMotionDoesNotOverrideSolidWallFurnitureOrExternalPrior() {
        let wall = MapRect(center: Point2(850, 400), width: 700, thickness: 10, rotationDeg: 0)
        let solid = MapRect(center: center, width: 1400, thickness: 10, rotationDeg: 0)
        let furniture = ShelfRect(code: "fixture", x: 850, y: 400, width: 700, height: 10, rotation: 0)
        let start = Point2(510, 440), step = Point2(0, -60)
        for (walk, external) in [(motion(wall: solid), false), (motion(furniture: [furniture]), false),
                                 (motion(wall: wall), true)] {
            let l = localizer(walk, at: start)
            l.config.wallSupportedLaneMotion = true
            l.setParticleCloudForTesting { start + Point2($0.isMultiple(of: 2) ? -90 : 90, 0) }
            if external { l.applyPositionPrior(start, sigmaCm: 100, weight: 1) }
            XCTAssertFalse(walk.wallMotionIsClear(from: start, to: start + step))
            let e = l.step(delta: step, feature: nil)
            XCTAssertTrue(e.converged)
            XCTAssertEqual(e.position.distance(to: start), 0, accuracy: 1e-7)
        }
    }

    func testKnownStartKeepsLaneOddsWhenTurningBeforeContact() {
        let walk = motion(wall: MapRect(center: Point2(850, 400), width: 700, thickness: 10, rotationDeg: 0))
        let known = MagneticConfig.tracking(odometry: .pdr, mapAreaM2: 120)
        var postCold = MagneticConfig.liveColdStart(visualOdometry: false, mapAreaM2: 120)
        postCold.applyTrackingStrategy()

        // Both lanes approach legally and turn left *before* the wall. Without a
        // magnetic update their relative weight should only differ in the post-cold profile.
        for (profile, odds) in [(known, 1.0), (postCold, exp(-0.75 * log(2.0)))] {
            let l = localizer(walk, at: Point2(487.5, 510), profile: profile)
            l.setParticleCloudForTesting { Point2($0.isMultiple(of: 2) ? 387.5 : 587.5, 510) }
            let x = (387.5 + odds * 587.5) / (1 + odds)
            l.step(delta: Point2(0, -70), feature: nil)
            XCTAssertEqual(l.particleMean.x, x, accuracy: 0.001)
            l.step(delta: Point2(-25, 0), feature: nil)
            XCTAssertEqual(l.particleMean.x, x - 25, accuracy: 0.001)
            XCTAssertEqual(l.particleMean.y, 440, accuracy: 0.001)
        }
    }

    func testCourseGateLeavesBothWalkableParallelLanesAtEqualOdds() {
        let walk = motion(wall: MapRect(center: Point2(850, 400), width: 700, thickness: 10, rotationDeg: 0))
        for gated in [false, true] {
            let l = localizer(walk, at: Point2(387.5, 487.5))
            l.config.wallClearancePrior = true
            l.config.courseGatedWallClearance = gated
            l.config.resampleThreshold = 0
            l.setParticleCloudForTesting { Point2(387.5, $0.isMultiple(of: 2) ? 437.5 : 537.5) }
            // Only the lower-y lane enters the radial band as it passes the wall
            // end. Both lanes have unobstructed forward travel.
            l.step(delta: Point2(200, 0), feature: nil)
            let odds = gated ? 1.0 : exp(-0.75 * log(2.0))
            XCTAssertEqual(l.particleMean.y, (odds * 437.5 + 537.5) / (1 + odds), accuracy: 0.001)
        }
    }

    func testClearanceDoesNotCompoundWithTickRateOrPersistAfterLeavingBand() {
        let walk = motion(wall: MapRect(center: Point2(850, 400), width: 700, thickness: 10, rotationDeg: 0))
        for (ticks, gated) in [(1, false), (7, false), (1, true), (7, true)] {
            let l = twoLaneTracker(walk, enabled: true)
            l.config.courseGatedWallClearance = gated
            for _ in 0..<ticks { l.step(delta: Point2(0, -70 / Double(ticks)), feature: nil) }
            // Right lane ends 12.5 cm from the hard raster in a 50 cm band.
            let odds = exp(-0.75 * log(2.0))
            XCTAssertEqual(l.particleMean.x, (387.5 + odds * 587.5) / (1 + odds), accuracy: 0.001)
            l.step(delta: Point2(0, 70), feature: nil)
            XCTAssertEqual(l.particleMean.x, 487.5, accuracy: 0.001)

            // Removing the wall mid-session must invalidate the cached geometry.
            l.replaceGeometry(walkable: motion(), raycaster: nil)
            l.step(delta: Point2(0, -70), feature: nil)
            XCTAssertEqual(l.particleMean.x, 487.5, accuracy: 0.001)
        }
    }

    func testClearanceDoesNotChangeSearchOrExternallyAidedOdds() {
        let walk = motion(wall: MapRect(center: Point2(850, 400), width: 700, thickness: 10, rotationDeg: 0))
        for searching in [false, true] {
            let l = twoLaneTracker(walk, enabled: true)
            if searching {
                l.config.uniformHeadingWhenUnknown = false  // Isolate geometry from the global yaw prior.
                l.reset(start: nil)
                l.setParticleCloudForTesting { Point2($0.isMultiple(of: 2) ? 387.5 : 587.5, 510) }
            } else {
                // Equal distance from both lanes.
                l.applyPositionPrior(Point2(487.5, 510), sigmaCm: 100, weight: 1)
            }
            l.step(delta: Point2(0, -70), feature: nil)
            XCTAssertEqual(l.particleMean.x, 487.5, accuracy: 0.001)
        }
    }

    func testHeadOnCornerRecoveryDoesNotChooseBetweenTwoClearFlanks() {
        let walk = motion(wall: MapRect(center: center, width: 50, thickness: 10, rotationDeg: 0))
        let start = center + Point2(0, 35), delta = Point2(0, -60)
        for dx in [-100.0, 100.0] {
            let launch = start + Point2(dx, 0)
            XCTAssertTrue(walk.wallMotionIsClear(from: start, to: launch))
            XCTAssertTrue(walk.wallMotionIsClear(from: launch, to: launch + delta * 2.5))
        }
        let l = localizer(walk, at: start, cornerRecovery: true)
        for _ in 0..<2 { _ = l.step(delta: delta, feature: nil) }
        let e = l.step(delta: delta, feature: nil)
        XCTAssertEqual(e.position, start)
        XCTAssertNil(e.positionChange)
        XCTAssertTrue(e.wallProbeActive)
    }

    func testHeadOnCornerRecoveryDoesNotGoAroundFurnitureOrThroughUnconnectedUnit() {
        let start = Point2(540, 435), delta = Point2(0, -60)
        let furniture = ShelfRect(code: "fixture", x: 850, y: 400, width: 700, height: 10, rotation: 0)
        let room1 = MapUnit(id: "left", category: "room", polygon: [
            Point2(0, 0), Point2(500, 0), Point2(500, 800), Point2(0, 800)])
        let room2 = MapUnit(id: "right", category: "room", polygon: [
            Point2(500, 0), Point2(1500, 0), Point2(1500, 800), Point2(500, 800)])
        var cfg = RoomGraph.Config()
        cfg.openSeams = false
        let split = WalkableMap(units: [room1, room2], doors: [],
            walls: [MapRect(center: Point2(850, 400), width: 700, thickness: 10, rotationDeg: 0)],
            obstacles: [], widthCm: 1500, heightCm: 800, config: cfg)
        for walk in [motion(furniture: [furniture]), split] {
            XCTAssertFalse(walk.wallMotionIsClear(from: start, to: start + delta))
            let l = localizer(walk, at: start, cornerRecovery: true)
            for _ in 0..<2 { _ = l.step(delta: delta, feature: nil) }
            let e = l.step(delta: delta, feature: nil)
            XCTAssertEqual(e.position, start)
            XCTAssertNil(e.positionChange)
            XCTAssertTrue(e.wallProbeActive)
        }
        XCTAssertFalse(split.wallMotionIsClear(from: start, to: Point2(465, 435)))
    }

    func testWallProbeCanYieldToLostAfterFiveMoreMetersWithoutProgress() throws {
        let walk = motion(wall: MapRect(center: center, width: 1150, thickness: 10, rotationDeg: 0))
        // Find the first walkable point on this side so reseeding cannot gain 30 cm
        // toward the wall, independent of raster thickness and inflation.
        let start = try XCTUnwrap((400..<460).map { Point2(725, Double($0)) }.first(where: { walk.isWalkable($0) }))
        let l = localizer(walk, at: start, cornerRecovery: true)
        for _ in 0..<3 { XCTAssertTrue(l.step(delta: Point2(0, -60), feature: nil).converged) }
        for _ in 0..<8 { XCTAssertTrue(l.step(delta: Point2(0, -60), feature: nil).converged) }
        XCTAssertFalse(l.step(delta: Point2(0, -60), feature: nil).converged)
        XCTAssertEqual(l.lostCount, 1)
    }

    func testAmbiguousSideNeedsTwoFreshMagneticUpdatesWithoutLosingTrack() {
        let walk = motion(wall: MapRect(center: center, width: 1150, thickness: 10, rotationDeg: 0))
        let here = Point2(725, 430), there = Point2(725, 370)
        let opposite = MagneticFeature(total: 90, vertical: -72, horizontal: 60)
        let l = localizer(walk, at: here, oppositeFeature: opposite)
        l.config.updateDistanceCm = 1
        l.config.resampleThreshold = 0
        l.config.lostConfidence = 1
        l.config.lostUpdates = 1
        for _ in 0..<2 {
            XCTAssertTrue(l.step(delta: Point2(0, -60), feature: nil).converged)
        }
        // The occupied cells straddle the wall at the moment of the short stall.
        l.setParticleCloudForTesting { $0.isMultiple(of: 2) ? here : there }
        let stalled = l.step(delta: Point2(0, -30), feature: nil)
        XCTAssertEqual(stalled.position, here)
        XCTAssertTrue(stalled.converged)
        let stale = l.step(delta: Point2(1, 0), feature: opposite, magneticReadingFresh: false)
        let first = l.step(delta: Point2(1, 0), feature: opposite)
        for e in [stale, first] {
            XCTAssertGreaterThan(e.position.y, 400)
            XCTAssertNotEqual(e.positionChange, .wallStallReanchor)
            XCTAssertTrue(e.converged)
        }
        let second = l.step(delta: Point2(1, 0), feature: opposite)
        XCTAssertTrue(second.converged)
        XCTAssertEqual(second.positionChange, .wallStallReanchor)
        XCTAssertLessThan(second.position.y, 400)
        XCTAssertLessThanOrEqual(second.position.distance(to: here), 100)
        XCTAssertTrue(walk.isWalkable(second.position))
        XCTAssertEqual(l.lostCount, 0)
    }

    func testTwoBlockedUpdatesOpenSameSideRetryAtRasterStaircase() {
        let walk = motion(wall: MapRect(center: center, width: 1000, thickness: 10, rotationDeg: angle))
        let start = center - tangent * 320 + normal * 22
        let drifted = tangent * 62 - normal * 29
        XCTAssertTrue(walk.isWalkable(start))
        XCTAssertFalse(walk.wallMotionIsClear(from: start, to: start + tangent * 62))
        let l = localizer(walk, at: start)
        for _ in 0..<2 {
            XCTAssertLessThan(l.step(delta: drifted, feature: nil).position.distance(to: start), 1e-7)
        }
        let retry = l.step(delta: drifted, feature: nil)
        XCTAssertTrue(retry.converged)
        XCTAssertEqual((retry.position - start).dot(tangent), 62, accuracy: 1e-7)
        XCTAssertGreaterThanOrEqual((retry.position - start).dot(normal), 49.99)
        XCTAssertTrue(walk.wallMotionIsClear(from: start, to: retry.position))
    }

    func testReportingAnchorCanRetryWhenLessThanNinetyPercentOfCloudIsBlocked() {
        let walk = motion(wall: MapRect(center: center, width: 1000, thickness: 10, rotationDeg: angle))
        let start = center - tangent * 320 + normal * 22
        let drifted = tangent * 62 - normal * 29
        let other = Point2(1070, 210)
        XCTAssertTrue(walk.wallMotionIsClear(from: other, to: other + drifted * 3))
        let l = localizer(walk, at: start)
        l.captureWallHits = true
        l.setParticleCloudForTesting { $0.isMultiple(of: 2) ? start : other }
        for _ in 0..<2 {
            let e = l.step(delta: drifted, feature: nil)
            XCTAssertEqual(e.position.distance(to: start), 0, accuracy: 1e-7)
            XCTAssertEqual(l.lastWallMotion?.belowGlobalRetryGate, true)
        }
        let retry = l.step(delta: drifted, feature: nil)
        XCTAssertTrue(retry.converged)
        XCTAssertEqual(l.lastWallMotion?.lateralAttempted, true)
        XCTAssertEqual((retry.position - start).dot(tangent), 62, accuracy: 1e-7)
        XCTAssertTrue(walk.wallMotionIsClear(from: start, to: retry.position))
    }

    func testRotatedFurnitureEdgeSlidesButFurnitureStaysHard() {
        let furniture = ShelfRect(code: "fixture", x: center.x, y: center.y, width: 1000, height: 80, rotation: angle)
        let walk = motion(furniture: [furniture])
        checkGlancingMotion(walk, start: center - tangent * 250 + normal * 74)
        XCTAssertFalse(walk.wallMotionIsClear(from: center + normal * 95, to: center - normal * 95))
    }

    private func doorMap(sealed: Bool) -> WalkableMap {
        let wall = MapRect(center: center, width: 1500, thickness: 10, rotationDeg: 0)
        let door = MapRect(center: center, width: 100, thickness: 12, rotationDeg: 0)
        let units = [
            MapUnit(id: "R2", polygon: [Point2(0, 400), Point2(1500, 400), floor[2], floor[3]]),
            MapUnit(id: "R3", polygon: [floor[0], floor[1], Point2(1500, 400), Point2(0, 400)])
        ]
        let shelf = ShelfRect(code: "fixture", x: sealed ? 750 : 650, y: 400,
                              width: sealed ? 180 : 120, height: 60, rotation: 0)
        return WalkableMap(units: units, doors: [door], walls: [wall], obstacles: [shelf],
                           widthCm: 1500, heightCm: 800)
    }

    func testVisualPriorThenPDRRecapturesThroughDoorOrWithholdsAtSealedDoor() {
        for (sealed, interruptEvidence) in [(false, false), (true, false), (false, true)] {
            let w = doorMap(sealed: sealed)
            let start = Point2(837.5, 462.5), cloud = Point2(837.5, 365)
            let l = localizer(w, at: start, cornerRecovery: true)
            l.applyPositionPrior(start, sigmaCm: 50, weight: 1)
            // The posterior has made the turn. Only seed it once: all subsequent motion
            // and observations go through the ordinary step -> estimate publication path.
            l.setParticleCloudForTesting { _ in cloud }
            let delta = Point2(0, -50)
            let f = MagneticFeature(total: 48, vertical: -32, horizontal: 36)
            var last = start
            XCTAssertFalse(w.wallMotionIsClear(from: start, to: cloud))
            for tick in 1...6 {
                let e = l.step(delta: delta, feature: f, magneticReadingFresh: !(interruptEvidence && tick == 4))
                XCTAssertTrue(w.wallMotionIsClear(from: last, to: e.position))
                XCTAssertLessThanOrEqual(e.position.distance(to: last), 300)
                XCTAssertTrue(l.externalPriorApplied)
                XCTAssertFalse(l.challengerActive)
                XCTAssertEqual(l.globalFallbackCount, 0)
                if tick < 5 || interruptEvidence {
                    XCTAssertEqual(e.position, start)
                    XCTAssertTrue(e.converged)
                    XCTAssertNil(e.positionChange)
                } else if sealed {
                    XCTAssertFalse(e.converged, "没有合法的局部路线不能继续报旧点，也不能穿家具找回")
                    XCTAssertEqual(e.position, start)
                } else {
                    XCTAssertTrue(e.converged)
                    XCTAssertEqual(e.positionChange, .wallStallReanchor)
                    if tick == 6 {
                        XCTAssertEqual(w.rooms?.roomId(at: e.position), "R3")
                        XCTAssertLessThanOrEqual(e.position.distance(to: l.particleMean), 100)
                    }
                }
                last = e.position
            }
            if sealed {
                // Regained support in the original room resumes reporting, not a
                // silent global cold start on the opposite side of the furniture.
                l.setParticleCloudForTesting { _ in start }
                let side = Point2(50, 0)
                XCTAssertFalse(l.step(delta: side, feature: f).converged)
                let back = l.step(delta: side, feature: f)
                XCTAssertTrue(back.converged)
                XCTAssertEqual(back.positionChange, .wallStallReanchor)
                XCTAssertEqual(w.rooms?.roomId(at: back.position), "R2")
                XCTAssertTrue(w.wallMotionIsClear(from: last, to: back.position))
                XCTAssertTrue(l.externalPriorApplied)
                XCTAssertEqual(l.globalFallbackCount, 0)
            }
        }
    }

    func testWithheldPDRFixCanRecoverFromReachableSupportBelowGlobalPeak() throws {
        let w = doorMap(sealed: true), rooms = try XCTUnwrap(w.rooms)
        let start = Point2(1000, 437.5), away = Point2(1000, 337.5)
        let l = localizer(w, at: start)
        l.config.localRecovery = true
        l.config.updateDistanceCm = 1
        l.setParticleCloudForTesting { _ in away }
        let f = MagneticFeature(total: 48, vertical: -32, horizontal: 36)
        // Three rejected windows; 2 m since the first. Both initial poses are walkable.
        XCTAssertTrue(w.isWalkable(start) && w.isWalkable(away))
        for dy in [-25.0, -100, -100] { l.step(delta: Point2(0, dy), feature: f) }
        XCTAssertFalse(l.isConverged)
        XCTAssertFalse(l.externalPriorApplied)
        let home = try XCTUnwrap(rooms.roomIndex(at: start))
        XCTAssertEqual(l.roomMasses(in: rooms)[home], 0.2, accuracy: 1e-7)
        let side = Point2(10, 0)
        XCTAssertFalse(l.step(delta: side, feature: f).converged, "Proposals alone are not a fix")

        // A compact, visible 45% mode returns while the stronger 55% is across the wall.
        // An intervening stale window breaks confirmation; the next two fresh ones suffice.
        l.setParticleCloudForTesting { $0 % 20 < 9 ? start : Point2(1000, 100) }
        for fresh in [true, false, true] {
            let e = l.step(delta: side, feature: f, magneticReadingFresh: fresh)
            XCTAssertFalse(e.converged)
            XCTAssertEqual(e.position, start)
        }
        let back = l.step(delta: side, feature: f)
        XCTAssertTrue(back.converged)
        XCTAssertEqual(back.positionChange, .wallStallReanchor)
        XCTAssertLessThan(back.position.distance(to: start + side * 4), 1e-7)
        XCTAssertTrue(w.wallMotionIsClear(from: start, to: back.position))
        XCTAssertEqual(l.lostCount, 0)
        XCTAssertEqual(l.globalFallbackCount, 0)
    }

    func testWithheldFixDistinguishesADominantLocalModeFromTwoReachableAlternatives() {
        // A sealed partition, a known publisher, and actual localizer updates. All points
        // are synthetic. Only the posterior is controlled, not the reporting decision.
        let cases = [(9, 3, true), (12, 5, true), (9, 9, false), (7, 2, false), (2, 1, false)]
        for (modeSlots, tailSlots, recover) in cases {
            let w = doorMap(sealed: true)
            let start = Point2(1000, 437.5), otherSide = Point2(1000, 100)
            let l = localizer(w, at: start)
            l.config.localRecovery = true
            l.config.updateDistanceCm = 1
            l.config.reportRoom = true
            let f = MagneticFeature(total: 48, vertical: -32, horizontal: 36)
            l.setParticleCloudForTesting { _ in Point2(1000, 337.5) }
            for dy in [-25.0, -100, -100] { l.step(delta: Point2(0, dy), feature: f) }
            XCTAssertFalse(l.isConverged)
            let mode = start - Point2(55, 0), tail = start + Point2(225, 0)
            XCTAssertTrue(w.wallMotionIsClear(from: start, to: mode))
            XCTAssertTrue(w.wallMotionIsClear(from: start, to: tail))
            XCTAssertFalse(w.wallMotionIsClear(from: start, to: otherSide))
            // In the positive control, 45% of the whole PF is one reachable compact
            // mode, 15% is a separated reachable tail, and 40% is across the wall.
            // The next control has enough mass in the original room for a precise report.
            // Negative controls: an equal split, a 35% mode that clears only a LOCAL
            // fraction threshold, and an 85% mode physically across the sealed wall.
            l.setParticleCloudForTesting { i in
                let slot = i % 20
                return slot < modeSlots ? mode : (slot < modeSlots + tailSlots ? tail : otherSide)
            }
            let stride = Point2(1, 0)
            for fresh in [true, false, true] {
                XCTAssertFalse(l.step(delta: stride, feature: f, magneticReadingFresh: fresh).converged)
            }
            let result = l.step(delta: stride, feature: f)
            XCTAssertEqual(result.converged, recover, "mode=\(modeSlots)/20, tail=\(tailSlots)/20")
            XCTAssertEqual(result.positionChange, recover ? .wallStallReanchor : nil)
            if recover {
                XCTAssertEqual(result.roomOnly, modeSlots == 9)  // keep the ordinary room-only gate
                XCTAssertLessThan(result.position.distance(to: mode + stride * 4), 1)
                XCTAssertTrue(w.wallMotionIsClear(from: start, to: result.position))
            } else {
                XCTAssertEqual(result.position, start)
            }
            XCTAssertEqual(l.globalFallbackCount, 0)
        }
    }

    func testRealDoorRemainsTraversableButWallDoesNot() {
        let wall = MapRect(center: center, width: 1400, thickness: 10, rotationDeg: 0)
        let door = MapRect(center: center, width: 100, thickness: 12, rotationDeg: 0)
        let units = [
            MapUnit(id: "R1", category: "room", polygon: [floor[0], floor[1], Point2(1500, 400), Point2(0, 400)]),
            MapUnit(id: "R2", category: "room", polygon: [Point2(0, 400), Point2(1500, 400), floor[2], floor[3]])
        ]
        let w = WalkableMap(units: units, doors: [door], walls: [wall], obstacles: [], widthCm: 1500, heightCm: 800)
        XCTAssertTrue(w.wallMotionIsClear(from: Point2(750, 455), to: Point2(750, 345)))
        XCTAssertFalse(w.wallMotionIsClear(from: Point2(925, 455), to: Point2(925, 345)))
        for x in [750.0, 925.0] {
            let start = Point2(x, 455)
            let l = localizer(w, at: start)
            l.config.wallClearancePrior = true
            let e = l.step(delta: Point2(0, -110), feature: nil)
            XCTAssertTrue(e.converged)
            XCTAssertEqual(e.position.y, x == 750 ? 345 : 455, accuracy: 1e-7)
        }
    }

    func testFlagOnlyOnSmallMapPDRProfiles() {
        XCTAssertFalse(MagneticConfig().wallCornerPassMotion)
        XCTAssertFalse(MagneticConfig().wallFlankProposals)
        XCTAssertFalse(MagneticConfig().wallSupportedLaneMotion)
        XCTAssertFalse(MagneticConfig().wallClearancePrior)
        XCTAssertFalse(MagneticConfig().courseGatedWallClearance)
        for area in [250.0, 4000.0] {
            for mode in [OdometrySource.pdr, .vio] {
                let expected = area == 250 && mode == .pdr
                XCTAssertEqual(MagneticConfig.tracking(odometry: mode, mapAreaM2: area).wallCornerPassMotion, expected)
                XCTAssertEqual(MagneticConfig.liveColdStart(visualOdometry: mode == .vio, mapAreaM2: area).wallCornerPassMotion, expected)
                XCTAssertEqual(MagneticConfig.tracking(odometry: mode, mapAreaM2: area).wallSupportedLaneMotion, expected)
                XCTAssertEqual(MagneticConfig.liveColdStart(visualOdometry: mode == .vio, mapAreaM2: area).wallSupportedLaneMotion, expected)
                XCTAssertEqual(MagneticConfig.tracking(odometry: mode, mapAreaM2: area).wallFlankProposals, expected)
                XCTAssertEqual(MagneticConfig.liveColdStart(visualOdometry: mode == .vio, mapAreaM2: area).wallFlankProposals, expected)
                XCTAssertFalse(MagneticConfig.tracking(odometry: mode, mapAreaM2: area).wallClearancePrior)
                XCTAssertEqual(MagneticConfig.liveColdStart(visualOdometry: mode == .vio, mapAreaM2: area).wallClearancePrior, expected)
                XCTAssertFalse(MagneticConfig.tracking(odometry: mode, mapAreaM2: area).courseGatedWallClearance)
                XCTAssertFalse(MagneticConfig.liveColdStart(visualOdometry: mode == .vio, mapAreaM2: area).courseGatedWallClearance)
            }
        }
        XCTAssertFalse(MagneticConfig().wallTangentMotion)
        XCTAssertFalse(MagneticConfig().wallCornerRecovery)
        XCTAssertTrue(MagneticConfig.liveColdStart(visualOdometry: false, mapAreaM2: 250).wallCornerRecovery)
        XCTAssertTrue(MagneticConfig.tracking(odometry: .pdr, mapAreaM2: 250).wallCornerRecovery)
        XCTAssertFalse(MagneticConfig.liveColdStart(visualOdometry: true, mapAreaM2: 250).wallCornerRecovery)
        XCTAssertFalse(MagneticConfig.tracking(odometry: .vio, mapAreaM2: 250).wallCornerRecovery)
        XCTAssertFalse(MagneticConfig.liveColdStart(visualOdometry: false, mapAreaM2: 4000).wallCornerRecovery)
        XCTAssertTrue(MagneticConfig.liveColdStart(visualOdometry: false, mapAreaM2: 250).wallTangentMotion)
        XCTAssertTrue(MagneticConfig.tracking(odometry: .pdr, mapAreaM2: 250).wallTangentMotion)
        XCTAssertFalse(MagneticConfig.liveColdStart(visualOdometry: true, mapAreaM2: 250).wallTangentMotion)
        XCTAssertFalse(MagneticConfig.tracking(odometry: .vio, mapAreaM2: 250).wallTangentMotion)
        XCTAssertFalse(MagneticConfig.liveColdStart(visualOdometry: false, mapAreaM2: 4000).wallTangentMotion)
    }
}
