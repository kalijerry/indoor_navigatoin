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
        var raw: [(tMs: Int64, v: (Double, Double, Double))] = []
        var inertial: [IMUSample] = []
        var poses: [SurveySession.Pose] = []
        let rawField = (bias.x + 20, bias.y + 5, bias.z + 40)
        for k in 0..<160 {
            let timestamp = t + Int64(k * 20)
            raw.append((timestamp, rawField))
            inertial.append(IMUSample(tMs: timestamp, ax: 0, ay: 0, az: 9.81, gx: 0, gy: 0, gz: 0, mx: 20, my: 5, mz: 45))
            poses.append(SurveySession.Pose(tMs: timestamp, a: Point2(Double(k * 3), 0), normal: true))
        }
        var session = SurveySession(name: "test", imu: inertial, raw: raw, poses: poses, anchors: [
            .init(tMs: t, kind: "start", map: Point2(60, 60), ar: .zero, heading: nil),
            .init(tMs: t, kind: "heading", map: Point2(60, 60), ar: .zero, heading: .pi / 2),
        ])
        let builder = SurveyMapBuilder(widthCm: 900, heightCm: 600, crosses: [])
        XCTAssertTrue(builder.biasObservations(session, index: 0, edits: nil).isEmpty)
        for i in session.imu.indices { session.imu[i].gravity = (0, 0, 9.81) }
        session.qualityDrops = [t...(t + 600)]
        let points = builder.biasObservations(session, index: 0, edits: nil) { $0 >= t + 1_000 }
        XCTAssertGreaterThan(points.count, 10)
        XCTAssertTrue(points.allSatisfy { $0.tMs >= t + 1_000 })
        let fallback = builder.prepare(session)
        XCTAssertEqual(fallback.0.magSource, "raw")
        session.samePlaceBias = (bias.x, bias.y, bias.z)
        let corrected = builder.prepare(session)
        XCTAssertEqual(corrected.0.magSource, "raw:same-place-bias")
        XCTAssertEqual(try XCTUnwrap(corrected.1.last?.1.vertical), 40, accuracy: 1e-7)
        XCTAssertEqual(fallback.0.sampleTimes, corrected.0.sampleTimes)
    }

    private func writeRoute(_ directory: URL, start: Int64, pose: Int, rawShift: FusionVec3 = .zero) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var imu = ["t_ms,ax,ay,az,gx,gy,gz,mx,my,mz,mag_acc,qw,qx,qy,qz,heading_deg,gvx,gvy,gvz"]
        var raw = ["t_ms,mx,my,mz"]
        var ar = ["t_ms,x_m,y_m,z_m,qx,qy,qz,qw,tracking,limited_reason"]
        var anchors = ["t_ms,kind,map_x_cm,map_y_cm,ar_x_cm,ar_z_cm,heading_rad,note"]
        let up = toDevice(gravity, pose: pose) * 9.81
        let saved = bias + FusionVec3(8, -5, 11) + rawShift
        for i in 0...2160 {
            let time = start + Int64(i * 20)
            let arX = Double(i * 2)
            let mapX = arX + 60
            let rawField = toDevice(field(at: mapX), pose: pose) + bias + rawShift
            let calibrated = rawField - saved
            imu.append("\(time),\(up.x),\(up.y),\(up.z),0,0,0,\(calibrated.x),\(calibrated.y),\(calibrated.z),2,0,0,0,0,,\(up.x),\(up.y),\(up.z)")
            raw.append("\(time),\(rawField.x),\(rawField.y),\(rawField.z)")
            ar.append("\(time),\(arX / 100),1.5,0,0,0,0,1,2,0")
            if i.isMultiple(of: 720) {
                let kind = i == 0 ? "start" : "reanchor"
                anchors.append("\(time),\(kind),\(mapX),60,\(arX),0,,")
            }
        }
        let csv = ["imu.csv": imu, "mag_raw.csv": raw, "arkit_pose.csv": ar, "anchors.csv": anchors]
        for (name, rows) in csv {
            try rows.joined(separator: "\n").write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let metadata: [String: Any] = [
            "imu_format": 4, "mag_calibration_device": device, "mag_bias_ut": [saved.x, saved.y, saved.z],
        ]
        try JSONSerialization.data(withJSONObject: metadata).write(to: directory.appendingPathComponent("meta.json"))
    }

    func testProductionBuildUsesLoadedBiasAndRetainsBaselineQualityAdmission() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("same-place-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let map = StoreMap(width: 4_500, height: 300, shelves: [], crosses: [])
        let start: Int64 = 1_700_000_000_000
        var sessions: [SurveySession] = []
        var ble: [[BLESample]] = []
        for i in 0..<4 {
            let time = start + Int64(i * 60_000)
            let dir = root.appendingPathComponent("route-\(i)")
            let shift = i == 3 ? FusionVec3(25, -12, 19) : .zero
            try writeRoute(dir, start: time, pose: min(i, 2), rawShift: shift)
            let session = try SurveySessionLoader.load(dir)
            XCTAssertEqual(session.magneticCalibrationDevice, device)
            sessions.append(session)
            let badWindows: [Int] = i == 3 ? [0, 1, 2, 3] : (i == 2 ? [0] : [])
            var readings: [BLESample] = []
            for window in badWindows {
                for delta in [1_000, 2_000, 3_000] {
                    readings.append(BLESample(tMs: time + Int64(window * 10_000 + delta), id: "far-tag", rssi: -60))
                }
            }
            ble.append(readings)
        }
        let fusion = MultiSessionFusion(map: map)
        let tags = ["far-tag": Point2(50, 2_000)]
        let off = MultiSessionFusion.ProductionOptions(registration: false, samePlaceBias: false)
        var on = off
        on.samePlaceBias = true
        let edit = SurveySegments.Edit(session: sessions[0].name, t0Ms: start + 25_000, t1Ms: start + 27_000,
                                       dx: 0, dy: 25, rotDeg: 0)
        let edits = [sessions[0].name: SurveySegments.SessionEdits(edits: [edit])]
        let baseline = try XCTUnwrap(fusion.buildProduction(sessions, ble: ble, tagPositions: tags, options: off, edits: edits))
        let candidate = try XCTUnwrap(fusion.buildProduction(sessions, ble: ble, tagPositions: tags, options: on, edits: edits))

        XCTAssertEqual(baseline.keptIndices, [0, 1, 2])
        XCTAssertEqual(candidate.keptIndices, baseline.keptIndices)
        XCTAssertEqual(candidate.quality.map(\.droppedSpans), baseline.quality.map(\.droppedSpans))
        XCTAssertEqual(candidate.quality[2].droppedSpans, [[0, 20]])
        XCTAssertEqual(candidate.registration, baseline.registration)
        XCTAssertEqual(candidate.rigid, baseline.rigid)
        XCTAssertEqual(candidate.all.tracks.map { $0.map(\.tMs) }, baseline.all.tracks.map { $0.map(\.tMs) })
        XCTAssertEqual(candidate.all.tracks.map { $0.map(\.p) }, baseline.all.tracks.map { $0.map(\.p) })
        XCTAssertTrue(candidate.all.tracks[0].contains { $0.tMs == start + 26_000 && $0.p.y == 85 })
        XCTAssertEqual(candidate.all.samples[2].map(\.tMs), baseline.all.samples[2].map(\.tMs))
        XCTAssertTrue(candidate.all.samples[2].allSatisfy { $0.tMs >= start + 140_000 })
        XCTAssertNil(baseline.samePlaceBias)
        XCTAssertEqual(try XCTUnwrap(candidate.samePlaceBias).attemptedSessions, 3)
        XCTAssertEqual(try XCTUnwrap(candidate.samePlaceBias).appliedSessions, 3)
        XCTAssertEqual(Set(candidate.samePlaceBiases.keys), Set([0, 1, 2]))
        XCTAssertEqual(candidate.all.reports.map(\.magSource), Array(repeating: "raw:same-place-bias", count: 3))
        let fitted = try XCTUnwrap(candidate.samePlaceBiases[2])
        XCTAssertLessThan((FusionVec3(fitted.0, fitted.1, fitted.2) - bias).norm, 1.5)
    }
}
