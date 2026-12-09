import Foundation

/// 人相对手机往哪个方向走：手机朝前、人往后退 / 横着走时，计步航向（= 手机朝向）会把位置推反。
///
/// 原理：每一步里，身体沿行走方向的水平加速度和竖直加速度在步频上有固定相位差
/// （实测 iPhone 手持看屏往前走 ≈ +75°，见 docs/gait-direction.md）。往后退时行走方向反了，
/// 投到「手机前向」上的那一路就差 180°；横着走时主要落在手机左右轴上。
/// 所以把水平加速度的步频分量按竖直分量相位旋回 75°，得到的二维向量就指向真实行走方向（相对手机）。
///
/// 只在手持看屏 / 竖持（手机前向有几何意义）时判断。
struct GaitDirectionDetector {
    enum Direction: Equatable {
        case forward, backward, left, right

        /// 加在手机航向上的偏角（rad，顺时针为正，与 FusionEKF 的 x = sin θ、y = cos θ 一致）。
        var offset: Double {
            switch self {
            case .forward: return 0
            case .backward: return Double.pi
            case .left: return -Double.pi / 2
            case .right: return Double.pi / 2
            }
        }

        /// 连续多少步同一证据才切换。往前走的离线数据里：单步「后退」证据最多连 2 步，
        /// 两步窗「侧走」证据（质量 > 0.5）最多连 3 步。
        var confirmSteps: Int {
            switch self {
            case .forward: return 2
            case .backward: return 3
            case .left, .right: return 4
            }
        }
    }

    /// 每步给出的判定。
    enum Decision: Equatable {
        /// 按这个偏角推这一步。
        case apply(offset: Double)
        /// 证据和当前方向不符，先把这一步攒着不推（等确认或否定）。
        case hold
        /// 攒着的步（含这一步）按 offset 一起补推，之后按它推。
        case commit(offset: Double)
    }

    /// 前向行走时水平（沿行走方向）相对竖直的步频相位差。
    static let phaseRad = FusionMath.radians(75)
    static let maxHeld = 4
    private static let windowMs: Int64 = 2_600

    private struct Sample {
        let t: Int64
        let v: Double
        let f: Double
        let r: Double
    }

    private var samples: [Sample] = []
    private var steps: [Int64] = []
    private(set) var state: Direction = .forward
    private var candidate: Direction?
    private var run = 0
    private(set) var heldCount = 0
    private(set) var diagnostics = GaitDirectionDiagnostics()

    var isHolding: Bool { heldCount > 0 }

    mutating func reset() {
        let d = diagnostics
        self = Self()
        diagnostics = d
    }

    /// 每个 IMU 样本调用一次（设备系加速度，含重力；up / forward 为设备系单位向量）。
    mutating func record(tMs: Int64, accel a: FusionVec3, up: FusionVec3, forward: FusionVec3) {
        let f = forward.horizontal(up: up)
        guard f.norm > 0.3, a.norm.isFinite else { return }
        let fh = f.normalized
        let rh = fh.cross(up)
        if let last = samples.last, tMs - last.t > 100 {
            samples.removeAll(keepingCapacity: true)
            steps.removeAll(keepingCapacity: true)
        }
        samples.append(Sample(t: tMs, v: a.dot(up), f: a.dot(fh), r: a.dot(rh)))
        if let i = samples.firstIndex(where: { tMs - $0.t <= Self.windowMs }), i > 0 { samples.removeFirst(i) }
    }

    /// 检出一步时调用。`handheld` = 当前携带方式下手机前向就是人面朝的方向（看屏 / 竖持 / 未知）。
    mutating func step(tMs: Int64, handheld: Bool) -> Decision {
        let previous = steps.last
        steps.append(tMs)
        if steps.count > 3 { steps.removeFirst(steps.count - 3) }
        // 停下来再走、换了拿法：回到默认的「往前」，攒着的按原方向放掉。
        if !handheld || previous.map({ tMs - $0 > 1_500 }) ?? true {
            return fallBack(to: .forward)
        }
        let evidence = self.evidence()
        guard let e = evidence, e != state else {
            if candidate == nil || evidence == state {
                // 与当前方向一致：攒着的按当前方向放掉。
                return fallBack(to: state)
            }
            // 没有证据：继续攒，但不超过上限。
            heldCount += 1
            if heldCount > Self.maxHeld { return fallBack(to: state) }
            return .hold
        }
        if candidate == e {
            run += 1
        } else {
            if candidate != nil, heldCount > 0 {
                // 换了候选：前面攒的连同这一步都按当前方向放掉，从这一步起重新计数。
                candidate = e
                run = 1
                heldCount = 0
                return .commit(offset: state.offset)
            }
            candidate = e
            run = 1
        }
        heldCount += 1
        diagnostics.holds += 1
        if run >= e.confirmSteps {
            state = e
            candidate = nil
            run = 0
            heldCount = 0
            diagnostics.switches += 1
            if e != .forward { diagnostics.nonForwardSwitches += 1 }
            return .commit(offset: e.offset)
        }
        return .hold
    }

    private mutating func fallBack(to direction: Direction) -> Decision {
        let had = heldCount > 0
        if direction != state { state = direction }
        candidate = nil
        run = 0
        heldCount = 0
        return had ? .commit(offset: state.offset) : .apply(offset: state.offset)
    }

    /// 单步窗判后退 / 往前，两步窗（一个步幅，左右脚晃动抵消）判侧走。
    private func evidence() -> Direction? {
        guard steps.count >= 2 else { return nil }
        let one = harmonic(from: steps[steps.count - 2], to: steps[steps.count - 1])
        var two: (angle: Double, quality: Double)?
        if steps.count >= 3, let a = harmonic(from: steps[steps.count - 3], to: steps[steps.count - 2]),
           let b = harmonic(from: steps[steps.count - 2], to: steps[steps.count - 1]) {
            let wf = a.wf + b.wf, wr = a.wr + b.wr
            two = (atan2(wr, wf), hypot(wf, wr) / max(a.power + b.power, 1e-9))
        }
        if let o = one {
            let angle = atan2(o.wr, o.wf), q = hypot(o.wf, o.wr) / max(o.power, 1e-9)
            if q > 0.3 && abs(angle) > FusionMath.radians(135) { return .backward }
        }
        if let s = two, s.quality > 0.5 {
            let a = abs(s.angle)
            if a > FusionMath.radians(50) && a < FusionMath.radians(130) { return s.angle > 0 ? .right : .left }
        }
        if let o = one {
            let angle = atan2(o.wr, o.wf), q = hypot(o.wf, o.wr) / max(o.power, 1e-9)
            if q > 0.3 && abs(angle) < FusionMath.radians(60) { return .forward }
        }
        return nil
    }

    /// 窗口 [start, end] 内的步频一次谐波：返回行走方向向量（手机前 / 右轴分量）和水平谐波幅度。
    private func harmonic(from start: Int64, to end: Int64) -> (wf: Double, wr: Double, power: Double)? {
        let dur = end - start
        guard (280...1200).contains(dur) else { return nil }
        let rows = samples.filter { $0.t > start && $0.t <= end }
        guard rows.count >= 9 else { return nil }
        let n = Double(rows.count)
        let mv = rows.reduce(0) { $0 + $1.v } / n
        let mf = rows.reduce(0) { $0 + $1.f } / n
        let mr = rows.reduce(0) { $0 + $1.r } / n
        var vc = 0.0, vs = 0.0, fc = 0.0, fs = 0.0, rc = 0.0, rs = 0.0
        for row in rows {
            let ph = 2 * Double.pi * Double(row.t - start) / Double(dur)
            let c = cos(ph), s = -sin(ph)
            vc += (row.v - mv) * c; vs += (row.v - mv) * s
            fc += (row.f - mf) * c; fs += (row.f - mf) * s
            rc += (row.r - mr) * c; rs += (row.r - mr) * s
        }
        let vAbs = hypot(vc, vs)
        let hAbs = hypot(hypot(fc, fs), hypot(rc, rs))
        // 步频幅度（2|X|/n，m/s²）：竖直 < 0.5 不像在走路；水平 < 0.25 判不出方向
        //（实测往前走水平幅度 P1 = 0.34、中位 1.0，竖直 P1 = 1.0）。
        guard 2 * vAbs / n > 0.5, 2 * hAbs / n > 0.25 else { return nil }
        // Re(X · conj(V) · e^{-iφ0}) / |V|
        let k = (cos(Self.phaseRad), -sin(Self.phaseRad))
        func project(_ xc: Double, _ xs: Double) -> Double {
            let pr = xc * vc + xs * vs, pi = xs * vc - xc * vs
            return (pr * k.0 - pi * k.1) / vAbs
        }
        return (project(fc, fs), project(rc, rs), hAbs)
    }
}

/// 会话统计（无时间戳）。
public struct GaitDirectionDiagnostics: Codable, Equatable {
    init(holds: Int = 0, switches: Int = 0, nonForwardSwitches: Int = 0) {
        self.holds = holds; self.switches = switches; self.nonForwardSwitches = nonForwardSwitches
    }
    public fileprivate(set) var holds = 0
    public fileprivate(set) var switches = 0
    public fileprivate(set) var nonForwardSwitches = 0

    public var line: String {
        "gait_direction: holds=\(holds) switches=\(switches) non_forward_switches=\(nonForwardSwitches)"
    }
}
