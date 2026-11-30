import XCTest
@testable import HPASSKit

final class MagneticWaypointAuditTests: XCTestCase {
    func testWaypointFeatureUsesCausalEventsAndExtractorTimestamp() throws {
        let imu = IMUSample(tMs: 1000, ax: 0, ay: 0, az: 9.8, gx: 0, gy: 0, gz: 0,
                            mx: 4, my: 0, mz: 12)
        var sensor = SurveySession(name: "fixture", imu: [imu],
                                   raw: [(1000, (10, 0, 18)), (1300, (1, 0, 3)), (1500, (5, 0, 16))],
                                   poses: [], anchors: [])
        sensor.appBias = (1, 0, 3)
        let samples = MagneticWaypointAudit.observations(sensor, at: [999, 1000, 1250, 1251, 1300, 1500])
        XCTAssertEqual(samples.map(\.status), ["no_feature", "available", "available", "stale", "stale", "available"])
        XCTAssertNil(samples[0].sampleMs)
        XCTAssertEqual(try XCTUnwrap(samples[1].vertical), 15, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(samples[1].horizontal), 9, accuracy: 1e-12)
        XCTAssertEqual(samples[4].sampleMs, 1000)
        XCTAssertNil(samples[4].vertical)
        XCTAssertEqual(samples[5].sampleMs, 1500)
    }

    func testCalibratedFallbackAndFreshStateBeforeRawBiasIsAvailable() throws {
        let imu = IMUSample(tMs: 100, ax: 0, ay: 0, az: 9.8, gx: 0, gy: 0, gz: 0,
                            mx: 6, my: 0, mz: 14)
        let first = SurveySession(name: "first", imu: [imu], raw: [], poses: [], anchors: [])
        let empty = SurveySession(name: "empty", imu: [], raw: [], poses: [], anchors: [])
        let extracted = try XCTUnwrap(MagneticWaypointAudit.observations(first, at: [100]).first)
        XCTAssertEqual(extracted.status, "available")
        XCTAssertEqual(extracted.sampleMs, 100)
        XCTAssertEqual(try XCTUnwrap(extracted.vertical), 14, accuracy: 1e-12)
        XCTAssertEqual(MagneticWaypointAudit.observations(empty, at: [100]).first?.status, "no_feature")
    }
}
