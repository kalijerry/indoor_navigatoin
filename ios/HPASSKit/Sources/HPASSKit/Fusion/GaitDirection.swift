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
            case .left, .right: return 5
            }
        }
    }

    /// 每步给出的判定。
    struct Decision: Equatable {
        /// 推步方向（相对手机航向）。
        var offset: Double
        /// 先把待定的步（攒着没推的、先按原方向推了的）全部按 offset 重推一遍。
        var flush = false
        /// 这一步先攒着不推。
        var hold = false
        /// 这一步照常推，但记下来：之后确认换方向时要按新方向重推。
        var provisional = false
    }

    /// 前向行走时水平（沿行走方向）相对竖直的步频相位差。
    static let phaseRad = FusionMath.radians(75)
    private static let windowMs: Int64 = 2_600

    private struct Sample {
        let t: Int64
        let v: Double
        let f: Double
        let r: Double
        let yaw: Double
    }

    private var samples: [Sample] = []
    private var steps: [Int64] = []
    private(set) var state: Direction = .forward
    private var candidate: Direction?
    private var run = 0
    /// 待定的步数（先推了的 + 攒着的）。
    private var pending = 0
    private(set) var diagnostics = GaitDirectionDiagnostics()

    var isHolding: Bool { pending > 1 }

    mutating func reset() {
        let d = diagnostics
        self = Self()
        diagnostics = d
    }

    /// 每个 IMU 样本调用一次（设备系加速度，含重力；up / forward 为设备系单位向量）。
    mutating func record(tMs: Int64, accel a: FusionVec3, up: FusionVec3, forward: FusionVec3, yaw: Double) {
        let f = forward.horizontal(up: up)
        guard f.norm > 0.3, a.norm.isFinite else { return }
        let fh = f.normalized
        let rh = fh.cross(up)
        if let last = samples.last, tMs - last.t > 100 {
            samples.removeAll(keepingCapacity: true)
            steps.removeAll(keepingCapacity: true)
        }
        samples.append(Sample(t: tMs, v: a.dot(up), f: a.dot(fh), r: a.dot(rh), yaw: yaw))
        if let i = samples.firstIndex(where: { tMs - $0.t <= Self.windowMs }), i > 0 { samples.removeFirst(i) }
    }

    /// 检出一步时调用。`handheld` = 当前携带方式下手机前向就是人面朝的方向（看屏 / 竖持 / 未知）。
    mutating func step(tMs: Int64, handheld: Bool) -> Decision {
        let previous = steps.last
        steps.append(tMs)
        if steps.count > 3 { steps.removeFirst(steps.count - 3) }
        // 停下来再走、换了拿法：回到默认的「往前」，待定的按原方向放掉。
        if !handheld || previous.map({ tMs - $0 > 1_500 }) ?? true {
            return fallBack(to: .forward)
        }
        // 没有证据（含转弯中）或与当前方向一致：不算连续，待定的按当前方向放掉。
        //（Android 手持数据里转弯段会零星交替出现后退 / 横走证据。）
        guard let e = evidence(), e != state else { return fallBack(to: state) }
        var flush = false
        if candidate == e {
            run += 1
        } else {
            // 新候选（或换了候选）：前面待定的按当前方向放掉，从这一步重新计数。
            flush = pending > 0
            candidate = e
            run = 1
            pending = 0
        }
        pending += 1
        if run >= e.confirmSteps {
            state = e
            candidate = nil
            run = 0
            pending = 0
            diagnostics.switches += 1
            if e != .forward { diagnostics.nonForwardSwitches += 1 }
            return Decision(offset: e.offset, flush: true)
        }
        // 第一步证据照常推（单步误判很常见，别让点顿一下）；连续两步起才攒着。
        if run == 1 { return Decision(offset: state.offset, flush: flush, provisional: true) }
        diagnostics.holds += 1
        return Decision(offset: state.offset, flush: flush, hold: true)
    }

    private mutating func fallBack(to direction: Direction) -> Decision {
        let had = pending > 0
        state = direction
        candidate = nil
        run = 0
        pending = 0
        return Decision(offset: state.offset, flush: had)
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
            if q > 0.4 && abs(angle) > FusionMath.radians(135) { return .backward }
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
        guard rows.count >= 9, let y0 = rows.first?.yaw, let y1 = rows.last?.yaw else { return nil }
        // 这一步里手机转了 > 25°（转弯、换手）：相位关系不可靠
        if abs(FusionMath.wrapPi(y1 - y0)) > FusionMath.radians(25) { return nil }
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
