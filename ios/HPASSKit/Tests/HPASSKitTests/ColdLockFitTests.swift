import XCTest
@testable import HPASSKit

/// 首锁前的唯一性 + 残差检查（`MagneticConfig.coldLockAlternativeRatio` / `coldLockMaxBiasUT`）。
/// 2026-12-07 办公室实测：冷启动走 3～5 m 就锁，起点整体偏了几米；有一次读数比地图里任何地方都强，照样锁了。
final class ColdLockFitTests: XCTestCase {

    /// 沿 x 变化、不重复的磁场
    private func unique(_ xCm: Double) -> MagneticFeature {
        let x = xCm / 100
        let bz = -42 + 6 * sin(0.9 * x) + 4 * sin(0.37 * x + 1) + 2 * sin(1.7 * x + 0.5)
        let bh = 24 + 5 * sin(0.6 * x + 2) + 3 * sin(1.3 * x)
        return MagneticFeature(total: (bz * bz + bh * bh).squareRoot(), vertical: bz, horizontal: bh)
    }

    /// 每 10 m 重复一次的磁场：只靠地磁永远分不出是哪一段
    private func periodic(_ xCm: Double) -> MagneticFeature {
        unique(xCm.truncatingRemainder(dividingBy: 1000) + 1000)
    }

    private func world(_ f: (Double) -> MagneticFeature) -> MagneticFieldMap {
        let w = 6000.0, h = 400.0, cell = 50.0
        let cols = Int(w / cell), rows = Int(h / cell)
        var cells = [MagneticFeature?](), sig = [MagneticFeature?]()
        for _ in 0..<rows {
            for i in 0..<cols {
                cells.append(f((Double(i) + 0.5) * cell))
                sig.append(MagneticFeature(total: 0.5, vertical: 0.5, horizontal: 0.5))
            }
        }
        return MagneticFieldMap(widthCm: w, heightCm: h, cellCm: cell, cells: cells, sigmas: sig)
    }

    private func office(gated: Bool) -> MagneticConfig {
        var c = MagneticConfig.liveColdStart(visualOdometry: false, mapAreaM2: 240)
        c.coldStartParticleCount = 3000
        c.coldChallengerParticleCount = 3000
        if !gated {
            c.coldLockAlternativeRatio = 0
            c.coldLockMaxBiasUT = 0
        }
        return c
    }

    /// 走 `steps` 步（每步 25 cm），返回第一次定到时走了多少步（nil = 没定到）
    private func firstLock(field: MagneticFieldMap, reading: (Double) -> MagneticFeature, gated: Bool,
                           steps: Int = 120) -> Int? {
        let loc = MagneticLocalizer(field: field, config: office(gated: gated), seed: 11)
        loc.reset(start: nil, headingUnknown: true)
        var truth = Point2(1300, 200)
        for k in 1...steps {
            let step = Point2(25, 0)
            truth = truth + step
            if loc.step(delta: step, feature: reading(truth.x)).converged { return k }
        }
        return nil
    }

    func testSmallMapPDRColdStartEnablesLockChecks() {
        let pdr = MagneticConfig.liveColdStart(visualOdometry: false, mapAreaM2: 240)
        XCTAssertEqual(pdr.coldLockAlternativeRatio, SmallMapColdStart.lockAlternativeRatio)
        XCTAssertEqual(pdr.coldLockMaxBiasUT, SmallMapColdStart.lockMaxBiasUT)
        let vio = MagneticConfig.liveColdStart(visualOdometry: true, mapAreaM2: 240)
        XCTAssertEqual(vio.coldLockAlternativeRatio, 0)
        XCTAssertEqual(vio.coldLockMaxBiasUT, 0)
        let large = MagneticConfig.liveColdStart(visualOdometry: false, mapAreaM2: 4000)
        XCTAssertEqual(large.coldLockAlternativeRatio, 0)
        XCTAssertEqual(large.coldLockMaxBiasUT, 0)
        XCTAssertEqual(MagneticConfig().coldLockAlternativeRatio, 0)
        XCTAssertEqual(MagneticConfig.tracking(odometry: .pdr).coldLockMaxBiasUT, 0)
    }

    /// 地图上可以分辨的走廊：检查打开后照样定到
    func testUniqueCorridorStillLocks() {
        let f = world(unique)
        XCTAssertNotNil(firstLock(field: f, reading: unique, gated: true))
    }

    /// 磁场每 10 m 重复：哪一段都一样对得上，不该宣布定到
    func testRepeatingCorridorDoesNotLock() {
        let f = world(periodic)
        XCTAssertNil(firstLock(field: f, reading: periodic, gated: true))
    }

    /// 读数整体比地图强 30 µT（地图里没有这么强的地方）：起伏对得上也不锁
    func testLargeFieldOffsetDoesNotLock() {
        let f = world(unique)
        let shifted: (Double) -> MagneticFeature = { x in
            let m = self.unique(x)
            let bz = m.vertical - 30
            return MagneticFeature(total: (bz * bz + m.horizontal * m.horizontal).squareRoot(), vertical: bz, horizontal: m.horizontal)
        }
        XCTAssertNil(firstLock(field: f, reading: shifted, gated: true))
    }
}
