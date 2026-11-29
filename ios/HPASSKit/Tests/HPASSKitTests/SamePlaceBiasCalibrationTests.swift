import XCTest
@testable import HPASSKit

final class SamePlaceBiasCalibrationTests: XCTestCase {
    private let bias = FusionVec3(101, -85, -630)
    private let device = String(repeating: "a", count: 64)
    private let gravity = FusionVec3(0, 0, 1)

    private func toDevice(_ world: FusionVec3, pose: Int) -> FusionVec3 {
        switch pose {
        case 1:
            let a = 0.95, c = cos(a), s = sin(a)
            return FusionVec3(world.x, c * world.y + s * world.z, c * world.z - s * world.y)
        case 2:
            let a = -0.85, c = cos(a), s = sin(a)
            return FusionVec3(c * world.x - s * world.z, world.y, s * world.x + c * world.z)
        default:
            return world
        }
    }

    private func field(at x: Double) -> FusionVec3 {
        FusionVec3(27 + 6 * sin(x / 340), 15 + 5 * cos(x / 260), 45 + 6 * sin(x / 190))
    }

    private func observations(session: Int, pose: Int, first: Int = 0, count: Int = 36,
                              onHeldOut: FusionVec3 = .zero) -> [SamePlaceBiasCalibration.Observation] {
        (first..<(first + count)).map { i in
            let x = Double(i * 120 + 60)
            let testOffset = (i / 2).isMultiple(of: 4) ? onHeldOut : .zero
            return .init(session: session, tMs: Int64(i * 1_000 + pose * 60_000), p: Point2(x, 60), heightCm: 200,
                         raw: toDevice(field(at: x), pose: pose) + bias + testOffset, up: toDevice(gravity, pose: pose))
        }
    }

    private func known(_ session: Int, observations: [SamePlaceBiasCalibration.Observation],
                       baseline: FusionVec3? = nil) -> SamePlaceBiasCalibration.Input {
        .init(index: session, device: device, observations: observations, baseline: baseline)
    }

    func testSameDeviceCrossSessionFitRecoversBiasAtDistinctHeldOutPlaces() throws {
        let sessions = (0...2).map { i in
            known(i, observations: observations(session: i, pose: i), baseline: bias + FusionVec3(8, -5, 11))
        }
        let (report, result) = SamePlaceBiasCalibration.fit(sessions) { _, _ in true }
        XCTAssertEqual(report.appliedSessions, 3)
        let summary = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(summary.reason, .accepted)
        XCTAssertEqual(summary.withinSessionPairs, 0)
        XCTAssertGreaterThan(summary.crossSessionPairs, 20)
        XCTAssertGreaterThanOrEqual(summary.heldOutCrossSessionPlaces, 3)
        XCTAssertGreaterThan(try XCTUnwrap(summary.baselineMedianUT), 1)
        XCTAssertLessThan(try XCTUnwrap(summary.correctedMedianUT), 1e-7)
        XCTAssertLessThan((try XCTUnwrap(result[1]) - bias).norm, 1e-7)
    }

    func testMissingOrDistinctDeviceIDsNeverPool() {
        let sessions: [SamePlaceBiasCalibration.Input] = (0...2).map { i in
            .init(index: i, device: i == 0 ? nil : String(repeating: i == 1 ? "b" : "c", count: 64),
                  observations: observations(session: i, pose: i), baseline: bias)
        }
        let (report, result) = SamePlaceBiasCalibration.fit(sessions) { _, _ in true }
        XCTAssertTrue(result.isEmpty)
        XCTAssertEqual(report.groups.count, 3)
        XCTAssertTrue(report.groups.allSatisfy { $0.crossSessionPairs == 0 && $0.reason == .insufficientObservations })
    }

    func testLegacySessionCanUseItsOwnRevisits() throws {
        let points = (0...2).flatMap { observations(session: 0, pose: $0) }
        let input = SamePlaceBiasCalibration.Input(index: 0, device: nil, observations: points, baseline: nil)
        let (report, result) = SamePlaceBiasCalibration.fit([input]) { _, _ in true }
        XCTAssertLessThan((try XCTUnwrap(result[0]) - bias).norm, 1e-7)
        XCTAssertEqual(report.groups[0].crossSessionPairs, 0)
        XCTAssertGreaterThan(report.groups[0].withinSessionPairs, 20)
    }

    func testSingleTiltAxisAndExistingGoodCalibrationAbstain() {
        let line = (0...1).map { i in known(i, observations: observations(session: i, pose: i)) }
        let (rankReport, rankResult) = SamePlaceBiasCalibration.fit(line) { _, _ in true }
        XCTAssertTrue(rankResult.isEmpty)
        XCTAssertEqual(rankReport.groups[0].reason, .poorConditioning)
        let calibrated = (0...2).map { i in known(i, observations: observations(session: i, pose: i), baseline: bias) }
        let (goodReport, goodResult) = SamePlaceBiasCalibration.fit(calibrated) { _, _ in true }
        XCTAssertTrue(goodResult.isEmpty)
        XCTAssertEqual(goodReport.groups[0].reason, .heldOutRegression)
    }

    func testSmallFootprintBarrierAndHeldOutCaseChangeAbstain() {
        let clustered = (0...2).map { i in known(i, observations: observations(session: i, pose: i, count: 4)) }
        let (footprint, all) = SamePlaceBiasCalibration.fit(clustered) { _, _ in true }
        XCTAssertEqual(footprint.groups[0].reason, .insufficientObservations)
        XCTAssertTrue(all.isEmpty)
        let altered = (0...2).map { i in
            known(i, observations: observations(session: i, pose: i, onHeldOut: i == 1 ? FusionVec3(32, 16, -30) : .zero))
        }
        let (blocked, blockedResult) = SamePlaceBiasCalibration.fit(altered) { _, _ in false }
        XCTAssertEqual(blocked.groups[0].candidatePairs, 0)
        XCTAssertTrue(blockedResult.isEmpty)
        let (holdout, holdoutResult) = SamePlaceBiasCalibration.fit(altered) { _, _ in true }
        XCTAssertTrue(holdoutResult.isEmpty)
        XCTAssertEqual(holdout.groups[0].reason, .heldOutResidual)
    }

    func testUsesAcceptedBiasForRawFeaturesAndRequiresTimedGravity() throws {
        let t: Int64 = 1_700_000_000_000
        let raw = (0..<160).map { k in (t + Int64(k * 20), (bias.x + 20, bias.y + 5, bias.z + 40)) }
        var session = SurveySession(name: "test", imu: raw.map { row in
            IMUSample(tMs: row.0, ax: 0, ay: 0, az: 9.81, gx: 0, gy: 0, gz: 0, mx: 20, my: 5, mz: 45)
        }, raw: raw, poses: raw.enumerated().map { i, row in
            .init(tMs: row.0, a: Point2(Double(i * 3), 0), normal: true)
        }, anchors: [
            .init(tMs: t, kind: "start", map: Point2(60, 60), ar: .zero, heading: nil),
            .init(tMs: t, kind: "heading", map: Point2(60, 60), ar: .zero, heading: .pi / 2),
        ])
        let builder = SurveyMapBuilder(widthCm: 900, heightCm: 600, crosses: [])
        XCTAssertTrue(builder.biasObservations(session, index: 0, edits: nil).isEmpty)
        for i in session.imu.indices { session.imu[i].gravity = (0, 0, 9.81) }
        session.qualityDrops = [t...(t + 600)]
        let points = builder.biasObservations(session, index: 0, edits: nil)
        XCTAssertGreaterThan(points.count, 10)
        XCTAssertTrue(points.allSatisfy { $0.tMs > t + 600 })
        let fallback = builder.prepare(session)
        XCTAssertEqual(fallback.0.magSource, "raw")
        session.samePlaceBias = (bias.x, bias.y, bias.z)
        let corrected = builder.prepare(session)
        XCTAssertEqual(corrected.0.magSource, "raw:same-place-bias")
        XCTAssertEqual(try XCTUnwrap(corrected.1.last?.1.vertical), 40, accuracy: 1e-7)
        XCTAssertEqual(fallback.0.sampleTimes, corrected.0.sampleTimes)
    }
}
