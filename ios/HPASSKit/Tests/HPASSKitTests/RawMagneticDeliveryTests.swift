import XCTest
@testable import HPASSKit

final class RawMagneticDeliveryTests: XCTestCase {
    let field = MagneticFeature(total: 46, vertical: 41, horizontal: 21)

    private func imu(_ t: Int64) -> IMUSample {
        IMUSample(tMs: t, ax: 0, ay: 0, az: 9.81, gx: 0, gy: 0, gz: 0, mx: 1, my: 20, mz: 42)
    }

    func testOffTickReadingsReachOneRealFusionOutput() {
        var config = FusionConfig()
        config.outputIntervalMs = 50
        let fusion = FusionEngine(corridors: [], config: config)
        fusion.setInitialPosition(.zero, headingRad: 0)
        var gate = MagObservationGate(), delivered = RawMagneticDelivery()
        var previouslyUsed: Int64?
        var before: [Int64] = [], after: [Int64] = [], sameTickOnly: [Int64] = []
        for t in stride(from: Int64(1000), through: 1250, by: 10) {
            // Asynchronous real rows, including two between outputs, and a pause.
            let hasRow = [1020, 1040, 1170].contains(t)
            if hasRow { gate.offer(field, tMs: t) }
            let rawMs = gate.current(at: t) == nil ? nil : gate.latest?.tMs
            let eager = rawMs != nil && rawMs != previouslyUsed
            if eager { previouslyUsed = rawMs }
            let output = fusion.process(imu(t))
            let used = delivered.take(rawMs, for: output)
            guard output != nil else { XCTAssertFalse(used); continue }
            if eager { before.append(t) }
            if hasRow { sameTickOnly.append(t) }
            if used { after.append(t) }
        }
        XCTAssertEqual(before, [], "Consuming on each IMU tick loses both readings")
        XCTAssertEqual(sameTickOnly, [], "Neither relevant replay row lands on an output tick")
        XCTAssertEqual(after, [1050, 1200], "Deliver newest eligible reading once, never the backlog")
    }

    func testInvalidRowsExpiryReplayAndReset() {
        let extractor = MagneticFeatureExtractor()
        let fusion = FusionEngine(corridors: [])
        fusion.setInitialPosition(.zero, headingRad: 0)
        let output = fusion.process(imu(1110))
        XCTAssertNotNil(output)
        var gate = MagObservationGate(), delivered = RawMagneticDelivery()
        extractor.updateGravity(imu(1000))
        func offer(_ vector: (Double, Double, Double), _ t: Int64) {
            if let f = extractor.processNew(magnetic: vector, tMs: t) { gate.offer(f, tMs: t) }
        }
        offer((1, 20, 42), 1000)
        offer((0, 0, 0), 1090) // extractor holds the prior feature, not new evidence
        XCTAssertNotNil(extractor.process(magnetic: (0, 0, 0), tMs: 1090), "Legacy sample-and-hold unchanged")
        XCTAssertEqual(gate.latest?.tMs, 1000)
        XCTAssertNil(gate.current(at: 1101), "Invalid raw row did not extend the 100 ms age")
        XCTAssertFalse(delivered.take(nil, for: output))
        offer((1, 20, 42), 1110) // equal field values, distinct sensor rows
        XCTAssertTrue(delivered.take(gate.latest?.tMs, for: output))
        XCTAssertFalse(delivered.take(1110, for: output))
        XCTAssertFalse(delivered.take(1105, for: output))
        delivered = RawMagneticDelivery()
        XCTAssertTrue(delivered.take(1110, for: output), "A new session has its own delivery cursor")
    }
}
