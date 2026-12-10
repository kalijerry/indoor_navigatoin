import XCTest
@testable import HPASSKit

final class MagBiasEstimatorTests: XCTestCase {
    private typealias Field = MagBiasEstimator.Field
    private let truth: Field = (-28, 148, -696)
    private let stale: Field = (24, -126, -717)
    private let band = 28.0...78.0

    // Nearly fixed walking posture: too little 3-D span for a sphere fit.
    private func reading(_ i: Int) -> (raw: Field, ios: Field) {
        let a = Double(i) * 0.13
        let field: Field = (32 + 3 * sin(a), 2 * cos(a), -43)
        return ((truth.0 + field.0, truth.1 + field.1, truth.2 + field.2),
                (field.0 + 0.4 * cos(a), field.1, field.2))
    }

    func testRejectedBiasRecoversThenTrustResumes() throws {
        let m = MagBiasEstimator(storedBias: stale, expectedTotalUT: band)
        let monitor = MagneticTrustMonitor()
        var events: [MagBiasEstimator.Event] = []
        var saved: [Double]?
        for i in 0..<750 {
            let t = Int64(i * 20), p = reading(i)
            if let e = m.addRaw(tMs: t, p.raw) { events.append(e) }
            if let e = m.addPair(tMs: t + 2, rawMs: t, raw: p.raw, calibrated: p.ios, accuracy: 2) {
                events.append(e)
                e.persist { b, action in
                    XCTAssertEqual(action, .replace)
                    XCTAssertNil(saved)
                    saved = [b.0, b.1, b.2]
                    return true
                }
            }
            if m.ownsField && m.source != .autoLearned {
                XCTAssertNil(m.corrected(p.raw))
                XCTAssertEqual(monitor.update(tMs: t, calibrated: (0, 0, 0), raw: nil,
                                              accuracy: m.fieldAccuracy), 0)
            }
        }
        XCTAssertEqual(events.map(\.kind), [.start, .estimate, .accepted])
        XCTAssertEqual(events.first?.samples, 160)
        XCTAssertEqual(events.last?.samples, 160)
        XCTAssertEqual(m.source, .autoLearned)
        let b = try XCTUnwrap(saved)
        for (x, y) in zip(b, [truth.0, truth.1, truth.2]) { XCTAssertEqual(x, y, accuracy: 0.5) }
        let field = try XCTUnwrap(m.corrected(reading(751).raw))
        XCTAssertGreaterThanOrEqual(monitor.update(tMs: 15_020, calibrated: field, raw: nil,
                                                   accuracy: m.fieldAccuracy), 0.5)
        XCTAssertFalse(m.polluted)
    }

    func testGoodSavedBiasNeverStartsTrainingOrWrites() {
        for auto in [false, true] {
            let m = MagBiasEstimator(storedBias: truth, storedAuto: auto, expectedTotalUT: band)
            for i in 0..<850 {
                let t = Int64(i * 20), p = reading(i)
                XCTAssertNil(m.addRaw(tMs: t, p.raw))
                XCTAssertNil(m.addPair(tMs: t, rawMs: t, raw: p.raw, calibrated: p.ios, accuracy: 2))
            }
            XCTAssertEqual(m.bias?.0, truth.0)
            XCTAssertEqual(m.bias?.1, truth.1)
            XCTAssertEqual(m.bias?.2, truth.2)
            XCTAssertFalse(m.ownsField)
            XCTAssertEqual(m.fieldAccuracy, 2)
            XCTAssertEqual(m.source, auto ? .autoLearned : .learned)
        }
    }

    // Yaw rotates the device through a fixed world field. Both centers pass the old median.
    // The varying quaternion sign is just a representation change, not an extra half turn.
    private func yawCheck(offset: Double, turnStart: Int, lagMs: Int64 = 0)
      -> (MagBiasEstimator, [MagBiasEstimator.Event]) {
        let saved: Field = (truth.0 + offset, truth.1, truth.2)
        let m = MagBiasEstimator(storedBias: saved, expectedTotalUT: band)
        var events: [MagBiasEstimator.Event] = []
        for i in 0..<320 {
            let t = Int64(i * 20), a = Double(max(0, i - turnStart)) * 0.04
            let raw: Field = (truth.0 + 30 * cos(a), truth.1 - 30 * sin(a), truth.2 + 40)
            let sign = i.isMultiple(of: 2) ? 1.0 : -1.0
            if let e = m.addRaw(tMs: t, raw) { events.append(e) }
            if let e = m.addSavedAttitude(tMs: t, rawMs: t - lagMs, raw: raw,
                                          attitude: (sign * cos(a/2), 0, 0, sign * sin(a/2))) {
                events.append(e)
            }
        }
        return (m, events)
    }

    func testShortTurnsDistinguishCentersInsideSameMapBand() throws {
        for turnStart in [0, 175] {  // evidence can arrive before or after raw sample 160
            for offset in [0.0, 24, 40] {
                let (m, events) = yawCheck(offset: offset, turnStart: turnStart)
                let median = try XCTUnwrap(m.savedMedianUT)
                XCTAssertTrue((13.0...93.0).contains(median))
                XCTAssertEqual(try XCTUnwrap(m.savedTurnScoreUT), offset, accuracy: 1e-6)
                XCTAssertEqual(m.savedTurnCount, 4)
                XCTAssertEqual(m.ownsField, offset > 25)
                if offset > 25 {
                    XCTAssertEqual(events.map(\.kind), [.start])
                    XCTAssertEqual(events.first?.reason, "saved_rotation_residual")
                    XCTAssertGreaterThanOrEqual(try XCTUnwrap(events.first?.tMs), 3180)
                    XCTAssertNil(m.bias)
                    XCTAssertEqual(m.source, .estimating)
                } else {
                    XCTAssertTrue(events.isEmpty)
                    XCTAssertEqual(m.bias?.0, truth.0 + offset)
                }
            }
        }
    }

    func testInsufficientTurnOrStalePairDoesNotVetoSavedCenter() {
        for (start, lag) in [(500, Int64(0)), (0, Int64(31))] {
            let (m, events) = yawCheck(offset: 40, turnStart: start, lagMs: lag)
            XCTAssertNotNil(m.savedMedianUT)
            XCTAssertNil(m.savedTurnScoreUT)
            XCTAssertTrue(events.isEmpty)
            XCTAssertEqual(m.source, .learned)
        }
    }

    func testTurnsAfterOpeningDeadlineDoNotStartRecovery() {
        let (m, _) = yawCheck(offset: 40, turnStart: 500)
        for i in 0..<100 {
            let t = Int64(15_001 + i * 20), a = Double(i) * 0.04
            let raw: Field = (truth.0 + 30 * cos(a), truth.1 - 30 * sin(a), truth.2 + 40)
            XCTAssertNil(m.addSavedAttitude(tMs: t, rawMs: t, raw: raw,
                                            attitude: (cos(a/2), 0, 0, sin(a/2))))
        }
        XCTAssertEqual(m.savedTurnCount, 0)
        XCTAssertFalse(m.ownsField)
    }

    func testSparseUnreliableOrRepeatedSamplesReachManualFallback() throws {
        let m = MagBiasEstimator(storedBias: stale, expectedTotalUT: band)
        _ = m.startStale(tMs: 0)
        let p = reading(0)
        for i in 0..<300 {
            let t = Int64(i * 20)
            // Low accuracy, then replay of just one raw timestamp: at most one valid pair.
            XCTAssertNil(m.addPair(tMs: t, rawMs: i < 150 ? t : 3_000, raw: p.raw, calibrated: p.ios,
                                   accuracy: i < 150 ? 0 : 2))
        }
        XCTAssertNil(m.tick(tMs: 29_999))
        let fallback = try XCTUnwrap(m.tick(tMs: 30_000)) // no sensor callbacks required
        XCTAssertEqual(fallback.kind, .timeout)
        XCTAssertEqual(fallback.samples, 1)
        XCTAssertEqual(m.source, .rejected)
        XCTAssertNil(m.corrected(p.raw))
        XCTAssertNil(m.tick(tMs: 31_000))
    }

    func testFailedMapOrIndependentResidualCannotOverwriteSavedBias() throws {
        for badMap in [false, true] {
            let m = MagBiasEstimator(storedBias: truth, expectedTotalUT: band)
            var stored = [truth.0, truth.1, truth.2]
            var checking = false
            var rejection: MagBiasEstimator.Event?
            _ = m.startStale(tMs: 0)
            for i in 0..<600 {
                let t = Int64(i * 20), p = reading(i)
                // Constant wrong center gives excellent residual but fails the map;
                // a jump only on unseen data gives plausible |B| but fails vector RMS.
                let dx = badMap ? 130.0 : (checking ? 12.0 : 0)
                let ios: Field = (p.ios.0 + dx, p.ios.1, p.ios.2)
                if let e = m.addPair(tMs: t, rawMs: t, raw: p.raw, calibrated: ios, accuracy: 2) {
                    e.persist { b, _ in stored = [b.0, b.1, b.2]; return true }
                    if e.kind == .estimate { checking = true }
                    if e.kind == .rejected { rejection = e; break }
                }
            }
            XCTAssertEqual(try XCTUnwrap(rejection).reason, badMap ? "field_out_of_range" : "pair_residual")
            XCTAssertEqual(m.source, .estimating)
            XCTAssertEqual(m.tick(tMs: 30_000)?.kind, .timeout)
            XCTAssertEqual(stored, [truth.0, truth.1, truth.2])
            XCTAssertNil(m.bias)
        }
    }

    func testExpiredButEquallyGoodCoefficientsAreOnlyRefreshed() throws {
        let m = MagBiasEstimator(storedBias: truth, expectedTotalUT: band)
        _ = m.startStale(tMs: 0)
        var accepted: MagBiasEstimator.Event?
        for i in 0..<600 {
            let t = Int64(i * 20), p = reading(i)
            if let e = m.addPair(tMs: t, rawMs: t, raw: p.raw, calibrated: p.ios, accuracy: 2), e.kind == .accepted {
                accepted = e
            }
        }
        let e = try XCTUnwrap(accepted)
        XCTAssertEqual(e.storeAction, .refresh)
        XCTAssertEqual(e.biasUT, [truth.0, truth.1, truth.2])
    }

    func testSparseValidationNeedsFortyDistinctReadingsEvenAfterFifteenSeconds() {
        let m = MagBiasEstimator(storedBias: stale, expectedTotalUT: band)
        _ = m.startStale(tMs: 0)
        let p = reading(0)
        for i in 0...250 {
            let t = Int64(i * 20)
            let e = m.addPair(tMs: t, rawMs: t, raw: p.raw, calibrated: p.ios, accuracy: 2)
            if i == 250 { XCTAssertEqual(e?.kind, .estimate) }
        }
        // 39 readings over 15.2 s, no acceptance. The 40th is also the first legal one.
        for i in 0..<40 {
            let t = Int64(5_100 + i * 400)
            let e = m.addPair(tMs: t, rawMs: t, raw: p.raw, calibrated: p.ios, accuracy: 2)
            if i < 39 { XCTAssertNil(e); XCTAssertNil(m.bias) }
            else { XCTAssertEqual(e?.kind, .accepted); XCTAssertEqual(e?.samples, 40) }
        }
    }
}
