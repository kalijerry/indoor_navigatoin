import XCTest
@testable import HPASSKit

final class StartupStrideAdaptationTests: XCTestCase {
    private let up = FusionVec3(0, 0, 1)

    private func event(_ tMs: Int64, lengthM: Double = 0.50) -> FusionStepEvent {
        FusionStepEvent(tMs: tMs, lengthM: lengthM, accelRange: 2.5)
    }

    func testCorrectionRequiresCompatibleCadenceAndRespectsBounds() {
        var fast = StartupStrideAdaptation()
        var slow = StartupStrideAdaptation()
        for tMs in [0, 500] as [Int64] {
            XCTAssertEqual(fast.stepLength(for: event(tMs), moving: true, maximumM: 0.55), 0.50)
        }
        for tMs in [0, 800] as [Int64] {
            XCTAssertEqual(slow.stepLength(for: event(tMs), moving: true, maximumM: 1), 0.50)
        }
        XCTAssertEqual(fast.stepLength(for: event(1000), moving: true, maximumM: 0.55), 0.55, accuracy: 1e-12)
        XCTAssertLessThan(slow.stepLength(for: event(1600), moving: true, maximumM: 1), 0.55)
        XCTAssertEqual(fast.stepLength(for: event(1350), moving: true, maximumM: 1), 0.50)
    }

    func testPostureChangeInvalidatesPendingStepsAndRequiresFreshCadence() {
        var model = StartupStrideAdaptation()
        _ = model.stepLength(for: event(0), moving: true, maximumM: 1)
        model.observe(tMs: 500, gyro: .zero, up: up, dynamicAccel: 0.8)
        _ = model.stepLength(for: event(500), moving: true, maximumM: 1)
        XCTAssertTrue(model.allowsInterpolation(tMs: 500))

        model.observe(tMs: 520, gyro: .zero, up: FusionVec3(0, 0.6, 0.8), dynamicAccel: 0.8)
        XCTAssertFalse(model.allowsInterpolation(tMs: 520))
        XCTAssertEqual(model.stepLength(for: event(560), moving: true, maximumM: 1), 0.50)
        XCTAssertEqual(model.stepLength(for: event(1050), moving: true, maximumM: 1), 0.50)
        XCTAssertEqual(model.stepLength(for: event(1550), moving: true, maximumM: 1), 0.50)
        XCTAssertGreaterThan(model.stepLength(for: event(2050), moving: true, maximumM: 1), 0.50)
    }

    func testIdleBeforeTrustedGaitCanRecoverButPauseAfterItDoesNotRearm() {
        var model = StartupStrideAdaptation()
        XCTAssertEqual(model.stepLength(for: event(0), moving: true, maximumM: 1), 0.50)
        model.observe(tMs: 15000, gyro: .zero, up: up, dynamicAccel: 0)
        XCTAssertFalse(model.allowsInterpolation(tMs: 15000))
        for tMs in [15100, 15600] as [Int64] {
            XCTAssertEqual(model.stepLength(for: event(tMs), moving: true, maximumM: 1), 0.50)
        }
        XCTAssertGreaterThan(model.stepLength(for: event(16100), moving: true, maximumM: 1), 0.50)

        model.observe(tMs: 17300, gyro: .zero, up: up, dynamicAccel: 0)
        XCTAssertFalse(model.allowsInterpolation(tMs: 17300))
        XCTAssertTrue(model.usesStartupInterpolation)
        for tMs in [18000, 18500, 19000] as [Int64] {
            XCTAssertEqual(model.stepLength(for: event(tMs), moving: true, maximumM: 1), 0.50)
            XCTAssertFalse(model.usesStartupInterpolation)
        }
    }

    func testStationaryNoiseAndIsolatedStepDoNotCreateAdditionalDisplacement() throws {
        let fusion = engine(enabled: true)
        for i in 0..<200 { _ = fusion.process(sample(i, amplitude: 0.06)) }
        let stationary = try XCTUnwrap(fusion.lastOutput)
        XCTAssertEqual(stationary.stepCount, 0)
        XCTAssertEqual(stationary.position, .zero)

        var count = 200
        var step: FusionOutput?
        while count < 350 && step == nil {
            let output = fusion.process(sample(count))
            if output?.stepDetected == true { step = output }
            count += 1
        }
        let isolated = try XCTUnwrap(step)
        XCTAssertEqual(isolated.stepCount, 1)
        XCTAssertEqual(isolated.position.y, 100 * isolated.stepLengthM, accuracy: 1e-8)
        for i in count..<(count + 100) {
            let output = try XCTUnwrap(fusion.process(sample(i, amplitude: 0)))
            XCTAssertEqual(output.position, isolated.position)
            XCTAssertEqual(output.stepCount, 1)
        }
    }

    func testConfirmedDistanceAndReturnToLegacyInterpolation() throws {
        XCTAssertFalse(FusionConfig().startupStrideAdaptation)
        let experiment = engine(enabled: true)
        let legacy = engine(enabled: false)
        var distanceM = 0.0
        var gains: [Double] = []
        var tailDifference: Double?
        for i in 0..<700 {
            let amplitude = (400..<510).contains(i) ? 0.0 : 1.55
            let s = sample(i, amplitude: amplitude)
            let baseline = try XCTUnwrap(legacy.process(s))
            let adaptive = try XCTUnwrap(experiment.process(s))
            XCTAssertEqual(adaptive.stepDetected, baseline.stepDetected)
            XCTAssertEqual(adaptive.stepCount, baseline.stepCount)
            if adaptive.stepDetected {
                distanceM += adaptive.stepLengthM
                gains.append(adaptive.stepLengthM - baseline.stepLengthM)
                if i < 350 {
                    XCTAssertEqual(adaptive.position.y, 100 * distanceM, accuracy: 1e-8)
                }
            }
            if i >= 350 {
                let difference = adaptive.position.y - baseline.position.y
                if let tailDifference {
                    XCTAssertEqual(difference, tailDifference, accuracy: 1e-8)
                } else {
                    tailDifference = difference
                }
                XCTAssertEqual(adaptive.stepLengthM, baseline.stepLengthM)
            }
        }
        XCTAssertGreaterThan(gains.count, 15)
        XCTAssertEqual(Array(gains.prefix(2)), [0, 0])
        XCTAssertGreaterThan(gains.max() ?? 0, 0.04)
        XCTAssertLessThanOrEqual(gains.max() ?? 0, 0.12)
        XCTAssertGreaterThan(try XCTUnwrap(tailDifference), 0)
    }

    func testResetAndDifferentFuturePreserveAnIdenticalPrefix() throws {
        let first = engine(enabled: true)
        let second = engine(enabled: true)
        let walking = try (0..<360).map { try XCTUnwrap(first.process(sample($0))) }
        let changedFuture = try (0..<360).map { i in
            let s = sample(i, amplitude: i < 160 ? 1.55 : 0, gyroX: i < 160 ? 0 : 2.2)
            return try XCTUnwrap(second.process(s))
        }
        first.reset()
        first.setInitialPosition(.zero, headingRad: 0)
        for i in 0..<160 {
            let reset = try XCTUnwrap(first.process(sample(i)))
            let original = walking[i]
            for comparison in [reset, changedFuture[i]] {
                XCTAssertEqual(comparison.position, original.position)
                XCTAssertEqual(comparison.stepLengthM, original.stepLengthM)
                XCTAssertEqual(comparison.stepCount, original.stepCount)
            }
        }
    }

    private func engine(enabled: Bool) -> FusionEngine {
        var config = FusionConfig()
        config.useMagneticHeading = false
        config.outputIntervalMs = 0
        config.startupStrideAdaptation = enabled
        let fusion = FusionEngine(corridors: [], config: config)
        fusion.setInitialPosition(.zero, headingRad: 0)
        return fusion
    }

    private func sample(_ i: Int, amplitude: Double = 1.55, gyroX: Double = 0) -> IMUSample {
        let az = FusionMath.gravity + amplitude * sin(4 * .pi * Double(i) * 0.02)
        return IMUSample(tMs: Int64(i) * 20, ax: 0, ay: 0, az: az,
                         gx: gyroX, gy: 0, gz: 0, mx: 0, my: 0, mz: 0)
    }
}
