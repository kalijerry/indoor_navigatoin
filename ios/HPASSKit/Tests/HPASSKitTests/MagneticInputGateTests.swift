import XCTest
@testable import HPASSKit

final class MagneticInputGateTests: XCTestCase {
    private func imu(_ t: Int64, inverted: Bool = false, mz: Double = 50) -> IMUSample {
        IMUSample(tMs: t, ax: 0, ay: 0, az: inverted ? -9.81 : 9.81,
                  gx: 0, gy: 0, gz: 0, mx: 0, my: 0, mz: mz)
    }

    private func shadow(raw: Bool) -> ShadowLocalizer {
        let value = MagneticFeature(total: 50, vertical: 50, horizontal: 0)
        let sigma = MagneticFeature(total: 2, vertical: 2, horizontal: 2)
        let field = MagneticFieldMap(widthCm: 1000, heightCm: 1000, cellCm: 50,
                                     cells: Array(repeating: value, count: 400),
                                     sigmas: Array(repeating: sigma, count: 400))
        let s = ShadowLocalizer(field: field, walkable: nil, useRawMag: raw, configure: {
            $0.particleCount = 100
            $0.coldStartParticleCount = 100
            $0.updateDistanceCm = 50
        })
        if raw { s.fixedBias = (0, 0, 0) }
        return s
    }

    func testIndependentClocksAndRejectedRowsCannotReplaceLastRaw() {
        var gate = MagneticInputGate()
        XCTAssertTrue(gate.acceptIMU(tMs: 1000))
        XCTAssertTrue(gate.acceptRaw((1, 2, 3), tMs: 1000))
        XCTAssertFalse(gate.acceptIMU(tMs: 1000))
        XCTAssertFalse(gate.acceptIMU(tMs: 980))
        XCTAssertFalse(gate.acceptRaw((9, 9, 9), tMs: 980))
        XCTAssertFalse(gate.acceptRaw((9, 9, 9), tMs: 1000))
        XCTAssertFalse(gate.acceptRaw((.nan, 2, 3), tMs: 1020))
        XCTAssertEqual(gate.raw?.tMs, 1000)
        XCTAssertEqual(gate.pairedRaw(at: 1030)?.0, 1)
        XCTAssertNil(gate.pairedRaw(at: 1031))
        XCTAssertNil(gate.pairedRaw(at: 969))
        XCTAssertTrue(gate.acceptRaw((1, 2, 3), tMs: 1020))
        XCTAssertTrue(gate.acceptIMU(tMs: 1010))
    }

    func testDelayedRawAndIMUDoNotPolluteNextLowPassValue() throws {
        let s = shadow(raw: true)
        s.imu(imu(1000))
        s.rawMag(tMs: 1000, (0, 0, 50))
        s.imu(imu(980, inverted: true))
        s.rawMag(tMs: 980, (0, 0, 120))
        s.rawMag(tMs: 1000, (0, 0, 120))
        s.rawMag(tMs: 1020, (0, 0, 50))
        XCTAssertEqual(s.latestFeatureSampleMs, 1020)
        XCTAssertEqual(try XCTUnwrap(s.latestFeature).vertical, 50, accuracy: 1e-9)
        s.forceReplayLoss()
        s.imu(imu(800))
        s.rawMag(tMs: 800, (0, 0, 40))
        XCTAssertEqual(s.latestFeatureSampleMs, 800)
        XCTAssertEqual(try XCTUnwrap(s.latestFeature).vertical, 40, accuracy: 1e-9)
    }

    func testRawPauseDuringTurnDoesNotLookLikeBiasJump() {
        var gate = MagneticInputGate()
        let trust = MagneticTrustMonitor()
        for t in stride(from: Int64(1000), through: 3000, by: 20) {
            if t <= 1500 { XCTAssertTrue(gate.acceptRaw((40, 0, 40), tMs: t)) }
            let field: (Double, Double, Double) = t < 1600 ? (30, 0, 40) : (0, 30, 40)
            XCTAssertEqual(trust.update(tMs: t, calibrated: field, raw: gate.pairedRaw(at: t), accuracy: 2), 1)
        }
        XCTAssertEqual(trust.jumpCount, 0)
    }

    func testPositioningSpikeDoesNotPolluteFollowingIMUOrRefreshTimestamp() throws {
        let extractor = MagneticFeatureExtractor()
        let limits = MagneticTrustMonitor.Config()
        extractor.normCheck = limits
        XCTAssertNotNil(extractor.processNew(imu(1000)))
        XCTAssertNil(extractor.processNew(imu(1020, mz: 500)))
        XCTAssertEqual(extractor.lastMagneticSampleMs, 1000)
        XCTAssertEqual(try XCTUnwrap(extractor.processNew(imu(1040))).total, 50, accuracy: 1e-9)
        extractor.reset()
        XCTAssertNil(extractor.processNew(imu(1100, mz: limits.minNormUT - 1)))
        XCTAssertNotNil(extractor.processNew(imu(1120, mz: limits.minNormUT)))
        XCTAssertNotNil(extractor.processNew(imu(1140, mz: limits.maxNormUT)))
        XCTAssertNil(extractor.processNew(imu(1160, mz: limits.maxNormUT + 1)))
        // No opt-in for map construction, so the original input range is unchanged.
        XCTAssertNotNil(MagneticFeatureExtractor().processNew(imu(1020, mz: 500)))
    }

    func testReplayChecksCorrectedFieldInsteadOfRawSensorMagnitude() throws {
        let s = shadow(raw: true)
        s.enablePositioningNormCheck()
        s.fixedBias = (0, 0, 300)
        s.imu(imu(1000))
        s.rawMag(tMs: 1000, (0, 0, 350))
        s.rawMag(tMs: 1020, (0, 0, 800))
        s.rawMag(tMs: 1040, (0, 0, 305))
        XCTAssertEqual(s.latestFeatureSampleMs, 1000)
        s.rawMag(tMs: 1060, (0, 0, 350))
        XCTAssertEqual(s.latestFeatureSampleMs, 1060)
        XCTAssertEqual(try XCTUnwrap(s.latestFeature).vertical, 50, accuracy: 1e-9)
        let diagnostic = shadow(raw: false)
        diagnostic.imu(imu(1000, mz: 500))
        XCTAssertEqual(try XCTUnwrap(diagnostic.latestFeature).total, 500, accuracy: 1e-9)
    }

    func testReplayConsumesEachCausalSampleOnceWithOrWithoutPoseTime() {
        let s = shadow(raw: false)
        let d = Point2(0, 60)
        s.imu(imu(1000))
        XCTAssertEqual(s.odometryStep(delta: d, tMs: 999)?.updates, 0)
        XCTAssertEqual(s.odometryStep(delta: d, tMs: 1250)?.updates, 1)
        XCTAssertEqual(s.odometryStep(delta: d, tMs: 1250)?.updates, 1)
        s.imu(imu(1300))
        XCTAssertEqual(s.odometryStep(delta: d, tMs: 1551)?.updates, 1)
        s.imu(imu(1600))
        XCTAssertEqual(s.odometryStep(delta: d, tMs: nil)?.updates, 2)
        XCTAssertEqual(s.odometryStep(delta: d, tMs: nil)?.updates, 2)
        s.imu(imu(1620))
        XCTAssertEqual(s.odometryStep(delta: d, tMs: nil)?.updates, 3)
    }
}
