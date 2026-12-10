import Foundation
import HPASSKit

/// 手机自带磁场（硬铁偏置）的本机存档。
///
/// 定位改用不含磁力计的姿态参考系（`.xArbitraryZVertical`）后，CoreMotion 不再给「iOS 校准后磁场」，
/// 实时定位的磁场 = 原始磁力计 − 这个偏置。偏置从哪来：
/// 1. 建图 / 采集会话（参考系含磁力计，有 iOS 校准值）结束时，用整次会话「原始 − 校准」的中位数存一份（`learned`）；
///    没有存档时的实时定位（参考系含磁力计）攒够 `liveMinSeconds` 秒，结束时也存一份（`live`），下次定位就用固定偏置；
///    「画 8 字」校准（MagCalibration.swift，陀螺仪姿态 + 原始磁力计）存的是 `calibrated`，一周内采集学到的差得多不覆盖它；
/// 2. 没有存档时，实时定位里用原始读数做球面拟合在线估计（`sphere_fit`，要手机转过足够多的朝向）。
/// 3. 定位时存档过期或不再匹配地图：独立验证通过后可存为 `auto_learned`，失败不删旧档。
/// 换保护壳 / 磁吸附件后偏置会变：建图或采集一次就会刷新存档。
enum MagBiasStore {
    private static let key = "hpass.magHardIron.v1"
    private static let writers = NSLock()

    struct Stored: Codable, Equatable {
        var bias: [Double]
        var savedMs: Int64
        var source: String
        func isFresh(at nowMs: Int64) -> Bool {
            Double(nowMs - savedMs) <= MagBiasStore.maxAgeDays * 86_400_000
        }
    }

    /// 存档超过这么多天不再直接用（换壳 / 加磁吸附件后偏置会变）。占位值，待自采 iPhone 双机数据标定
    static let maxAgeDays = 30.0
    /// 实时定位学偏置：至少攒这么多秒「原始 − 校准」才存（短了中位数还在跟着 iOS 漂）
    static let liveMinSeconds = 30
    /// 采集学到的偏置和一周内画 8 字校准的相差超过这个（µT）就不覆盖校准值
    static let learnedOverrideUT = 30.0

    static func load() -> Stored? {
        guard let d = UserDefaults.standard.data(forKey: key),
              let s = try? JSONDecoder().decode(Stored.self, from: d), s.bias.count == 3 else { return nil }
        return s
    }

    /// 还能用的存档：没过期。定位开始时按它选参考系（有就不用磁力计参与姿态）
    static func loadValid(nowMs: Int64 = Fmt.nowMs()) -> Stored? {
        guard let s = load(), s.isFresh(at: nowMs) else { return nil }
        return s
    }

    @discardableResult
    static func save(_ b: (Double, Double, Double), source: String) -> Bool {
        writers.lock(); defer { writers.unlock() }
        return write(b, source: source)
    }

    /// Compare to the exact record evaluated on the independent validation window.
    static func saveAutomatic(_ b: MagBiasEstimator.Field, action: MagBiasEstimator.StoreAction,
                              replacing expected: Stored?) -> Bool {
        writers.lock(); defer { writers.unlock() }
        guard load() == expected else { return false }
        switch action {
        case .keep: return false
        case .refresh:
            guard let expected, expected.bias == [b.0, b.1, b.2] else { return false }
            return write(b, source: expected.source)
        case .replace: return write(b, source: MagBiasEstimator.Source.autoLearned.rawValue)
        }
    }

    private static func write(_ b: (Double, Double, Double), source: String) -> Bool {
        let s = Stored(bias: [b.0, b.1, b.2], savedMs: Fmt.nowMs(), source: source)
        guard let d = try? JSONEncoder().encode(s) else { return false }
        UserDefaults.standard.set(d, forKey: key)
        AppLog.i("地磁", "存下本机磁力计偏置（\(source)）：\(Int(b.0)), \(Int(b.1)), \(Int(b.2)) µT")
        return true
    }
}

/// 采集会话里顺带学偏置：原始磁力计（传感器线程）和 iOS 校准后磁场（IMU 线程）配对，结束时存档。线程安全。
final class MagBiasLearner: @unchecked Sendable {
    private let lock = NSLock()
    /// 整次会话的中位数（和云端建图 SurveyMapBuilder.features 同一个口径）；不够 20 秒不存
    private let tracker = RawBiasTracker(windowSeconds: 3600, minSeconds: 20)
    private var lastRaw: (t: Int64, v: (Double, Double, Double))?

    func reset() {
        lock.lock(); tracker.reset(); lastRaw = nil; lock.unlock()
    }

    func addRaw(tMs: Int64, _ v: (Double, Double, Double)) {
        lock.lock(); lastRaw = (tMs, v); lock.unlock()
    }

    func addCalibrated(_ s: IMUSample) {
        guard s.magValid, s.magAccuracy >= 1 else { return }
        lock.lock(); defer { lock.unlock() }
        guard let r = lastRaw, abs(r.t - s.tMs) <= 30 else { return }
        tracker.add(tMs: s.tMs, raw: r.v, calibrated: s.mag)
    }

    /// 学到了就存档（会话结束时调用）。
    func persistIfReady() {
        lock.lock(); let b = tracker.bias; lock.unlock()
        guard let b else { return }
        // 一周内「画 8 字」校准出来的偏置比「原始 − iOS 校准」可靠（iOS 跟不上偏置跳变）：差得多就不覆盖
        if let s = MagBiasStore.load(), s.source == "calibrated",
           Double(Fmt.nowMs() - s.savedMs) < 7 * 86_400_000 {
            let d = ((b.0 - s.bias[0]) * (b.0 - s.bias[0]) + (b.1 - s.bias[1]) * (b.1 - s.bias[1])
                     + (b.2 - s.bias[2]) * (b.2 - s.bias[2])).squareRoot()
            if d > MagBiasStore.learnedOverrideUT {
                AppLog.w("地磁", "采集学到的偏置和画 8 字校准的差 \(Int(d)) µT，保留校准值（iOS 校准可能还没跟上）")
                return
            }
        }
        MagBiasStore.save(b, source: "learned")
    }
}
