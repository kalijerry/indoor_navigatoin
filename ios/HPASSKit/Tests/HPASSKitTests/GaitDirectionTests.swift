import Foundation
import XCTest
@testable import HPASSKit

/// 手机朝前（看屏），人往后退 / 横着走：推步方向要跟真实行走方向，而不是手机朝向。
final class GaitDirectionTests: XCTestCase {
    /// `walkYaw`：真实行走方向相对手机朝向（逆时针，rad）。手机一直朝地图 +y。
    /// `segments`：(起始秒, 行走方向) 分段。
    private func simulate(_ segments: [(Double, Double)], seconds: Double = 13, enabled: Bool = true,
                          apAmplitude: Double = 1.6) -> [FusionOutput] {
        var cfg = FusionConfig.live(hasCorridors: false, compass: false, carryMotion: true, mapAreaM2: 500)
        cfg.gaitDirectionPDR = enabled
        cfg.outputIntervalMs = 0
        cfg.motion.internalClassifier = false
        cfg.motion.adaptiveStepDetection = false
        let engine = FusionEngine(corridors: [], config: cfg)
        engine.setInitialPosition(.zero, headingRad: 0)
        var out: [FusionOutput] = []
        for i in 0...Int(seconds * 50) {
            let t = Double(i) * 0.02
            let walk = segments.last { $0.0 <= t }?.1 ?? 0
            let phase = 2 * Double.pi * t / 0.60
            let ap = -apAmplitude * sin(phase)          // 沿行走方向
            let worldX = -sin(walk) * ap
            let worldY = cos(walk) * ap
            let worldZ = FusionMath.gravity + 2.5 * cos(phase)
            let sample = IMUSample(tMs: Int64(i * 20), ax: worldX, ay: worldY, az: worldZ,
                                   gx: 0, gy: 0, gz: 0, mx: 0, my: 0, mz: 0,
                                   gravity: (0, 0, FusionMath.gravity))
            if let row = engine.process(sample) { out.append(row) }
        }
        return out
    }

    private func displacement(_ rows: [FusionOutput], from a: Int64, to b: Int64) throws -> Point2 {
        let s = try XCTUnwrap(rows.first { $0.tMs >= a })
        let e = try XCTUnwrap(rows.last { $0.tMs <= b })
        return e.position - s.position
    }

    func testForwardWalkUnchanged() throws {
        let rows = simulate([(0, 0)])
        let d = try displacement(rows, from: 0, to: 13_000)
        let legacy = try displacement(simulate([(0, 0)], enabled: false), from: 0, to: 13_000)
        XCTAssertGreaterThan(d.y, 800)
        XCTAssertEqual(d.y, legacy.y, accuracy: 1)
        XCTAssertEqual(d.x, legacy.x, accuracy: 1)
    }

    func testWalkingBackwardMovesBackward() throws {
        let rows = simulate([(0, Double.pi)])
        let d = try displacement(rows, from: 0, to: 13_000)
        XCTAssertLessThan(d.y, -700, "倒着走应该往 −y 走：\(d)")
        let legacy = try displacement(simulate([(0, Double.pi)], enabled: false), from: 0, to: 13_000)
        XCTAssertGreaterThan(legacy.y, 700)  // 旧逻辑按手机朝向往前推
    }

    func testForwardThenBackwardThenForward() throws {
        let rows = simulate([(0, 0), (4.5, Double.pi), (9, 0)], seconds: 14)
        let fwd = try displacement(rows, from: 0, to: 4_400)
        let back = try displacement(rows, from: 4_500, to: 8_900)
        let again = try displacement(rows, from: 9_000, to: 14_000)
        XCTAssertGreaterThan(fwd.y, 250)
        // 确认要 3 步，期间先攒着不推，确认后整段补推：这一段净位移应明显往后
        XCTAssertLessThan(back.y, -150, "\(back)")
        XCTAssertGreaterThan(again.y, 150, "\(again)")
        let end = try XCTUnwrap(rows.last).position
        XCTAssertLessThan(abs(end.x), 30)
    }

    func testSidestepMovesSideways() throws {
        // 行走方向逆时针 90°（手机朝 +y，人往 −x，即左边）
        let rows = simulate([(0, Double.pi / 2)])
        let d = try displacement(rows, from: 0, to: 13_000)
        XCTAssertLessThan(d.x, -500, "\(d)")
        XCTAssertLessThan(abs(d.y), abs(d.x) / 2)
        let right = try displacement(simulate([(0, -Double.pi / 2)]), from: 0, to: 13_000)
        XCTAssertGreaterThan(right.x, 500, "\(right)")
    }

    func testWeakGaitSignalStaysForward() throws {
        // 水平分量几乎没有（手机拿得很稳）：判不出来就按手机朝向走，不攒着不动
        let rows = simulate([(0, Double.pi)], apAmplitude: 0.02)
        let d = try displacement(rows, from: 0, to: 13_000)
        XCTAssertGreaterThan(d.y, 700)
    }
}
