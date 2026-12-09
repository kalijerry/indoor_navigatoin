import Foundation

/// AR 实景导航的「地图 ↔ ARKit」对齐和显示状态。**只用于显示，不反馈给定位。**
///
/// 输入（每次界面刷新，约 5 Hz）：定位引擎给出的地图位置（cm，可为 nil）、定位是否可信、ARKit 相机位置 (x, z)（cm）、
/// ARKit 跟踪是否正常。输出：一个平滑过的 `MapARTransform`（地图 → ARKit）和当前该显示什么（`Status`）。
///
/// 做法：
/// - 旋转 φ：走过的地图轨迹和 ARKit 轨迹做二维 Procrustes（`ARMapRotationFit`，要求最近至少走了 3 m）。
/// - 平移：map ≈ R(φ)·a + o。o 每次按当前点对算出目标值，再做时间常数 `smoothingSec` 的低通，
///   这样地磁把位置修正一下，AR 里的路线是滑过去的，不会一跳一跳；差得太远（> `snapCm`，比如重新定位）就直接跳过去。
/// - 轨迹拟合的残差太大（地图轨迹和 ARKit 轨迹形状对不上）就不显示，回到「再走几步」。
///
/// 只要没对齐、定位不可信、或 ARKit 跟踪不正常，就**不画路线**，只给提示：宁可不画，也不画错。
public final class ARNavAligner {
    public enum Status: Equatable {
        /// 还没有位置（定位中）
        case waitingForFix
        /// 有位置，在等走够距离算旋转；progress 0…1
        case walkToAlign(progress: Double)
        /// 已对齐，可以画路线
        case ready
        /// 定位信号弱 / 位置暂停更新
        case positionLost
        /// ARKit 跟踪不正常（太暗、遮挡、晃得太快）
        case trackingLimited
    }

    /// 低通的时间常数（秒）
    public var smoothingSec = 1.5
    /// 平移差这么多（cm）以上直接跳过去，不慢慢滑
    public var snapCm = 500.0
    /// 轨迹拟合残差（RMS，cm）超过它就认为没对齐
    public var maxResidualCm = 150.0
    /// ARKit 跟踪不正常持续这么久（秒）才算 trackingLimited（偶尔一帧不正常不闪）
    public var trackingGraceSec = 1.0

    public let rotFit = ARMapRotationFit()

    public private(set) var status: Status = .waitingForFix
    /// 平滑过的变换（地图 → ARKit）；status == .ready 时才该用来画路线
    public private(set) var transform: MapARTransform?
    /// 最近一次轨迹拟合的残差（cm）
    public private(set) var residualCm: Double?

    private var phi: Double?
    private var offset: Point2?
    private var lastT: Double?
    private var badTrackingSince: Double?
    private var recent: [(a: Point2, m: Point2)] = []

    public init() {}

    public func reset() {
        rotFit.reset()
        status = .waitingForFix
        transform = nil
        residualCm = nil
        phi = nil
        offset = nil
        lastT = nil
        badTrackingSince = nil
        recent.removeAll()
    }

    /// 喂一次数据，返回新的状态。
    /// - Parameters:
    ///   - tSec: 单调时间（秒）
    ///   - map: 引擎当前显示的位置（cm）；nil = 还没定位
    ///   - positionTrusted: 定位可信（不是「信号弱 / 暂停」）
    ///   - ar: ARKit 相机位置 (x, z)（cm）；nil = 还没有帧
    ///   - trackingNormal: ARKit 跟踪状态是 normal
    @discardableResult
    public func update(tSec: Double, map: Point2?, positionTrusted: Bool, ar: Point2?, trackingNormal: Bool) -> Status {
        let dt = lastT.map { max(0, min(tSec - $0, 2)) } ?? 0
        lastT = tSec

        if trackingNormal { badTrackingSince = nil } else if badTrackingSince == nil { badTrackingSince = tSec }
        guard let m = map, let a = ar else {
            status = map == nil ? .waitingForFix : status
            if map == nil { transform = nil }
            return status
        }
        if trackingNormal {
            // 只在 ARKit 跟踪正常时收点对：跟踪不正常时 ARKit 位置会漂
            rotFit.add(ar: a, map: m)
            recent.append((a, m))
            if recent.count > 150 { recent.removeFirst(recent.count - 150) }
        }
        if let newPhi = rotFit.phi {
            if let p = phi {
                // 旋转也平滑：每秒最多跟上差值的 1 − e^(−dt/τ)
                let d = atan2(sin(newPhi - p), cos(newPhi - p))
                phi = p + d * blend(dt)
            } else {
                phi = newPhi
            }
        }
        guard let phi else {
            transform = nil
            status = positionTrusted ? .walkToAlign(progress: min(rotFit.spanCm / rotFit.minSpanCm, 0.99)) : .positionLost
            return status
        }
        let c = cos(phi), s = sin(phi)
        let ra = Point2(a.x * c - a.y * s, a.x * s + a.y * c)
        let target = m - ra
        if let o = offset, o.distance(to: target) < snapCm {
            offset = o + (target - o) * blend(dt)
        } else {
            offset = target
        }
        let o = offset!
        // 地图 → ARKit：pRef = R a + o 与 aRef = a 是同一点
        transform = MapARTransform(pRef: ra + o, aRef: a, phi: phi)
        residualCm = fitResidual(phi: phi)

        if let b = badTrackingSince, tSec - b >= trackingGraceSec {
            status = .trackingLimited
        } else if !positionTrusted {
            status = .positionLost
        } else if let r = residualCm, r > maxResidualCm {
            status = .walkToAlign(progress: 0.5)
        } else {
            status = .ready
        }
        return status
    }

    private func blend(_ dt: Double) -> Double {
        smoothingSec <= 0 ? 1 : 1 - exp(-dt / smoothingSec)
    }

    /// 最近点对在当前旋转下的形状残差（各自去均值后的 RMS），不受平移影响。
    private func fitResidual(phi: Double) -> Double? {
        guard recent.count >= 8 else { return nil }
        let n = Double(recent.count)
        let ca = recent.reduce(Point2.zero) { $0 + $1.a } * (1 / n)
        let cm = recent.reduce(Point2.zero) { $0 + $1.m } * (1 / n)
        let c = cos(phi), s = sin(phi)
        var sum = 0.0
        for p in recent {
            let a = p.a - ca, m = p.m - cm
            let ra = Point2(a.x * c - a.y * s, a.x * s + a.y * c)
            let d = m - ra
            sum += d.dot(d)
        }
        return (sum / n).squareRoot()
    }
}

/// 在路线上从当前位置往前截一段（cm）给 AR 画：只画前方这一段，远处的路线穿墙乱画反而误导。
public enum RouteAhead {
    /// 把 `p` 投影到折线上，返回从投影点开始、往前 `lengthCm` 的一段折线（含投影点）。少于 2 个点返回空。
    public static func slice(_ pts: [Point2], from p: Point2, lengthCm: Double) -> [Point2] {
        guard pts.count >= 2 else { return [] }
        var best = (seg: 0, t: 0.0, d: Double.infinity)
        for i in 1..<pts.count {
            let a = pts[i - 1], b = pts[i]
            let ab = b - a
            let l2 = ab.dot(ab)
            let t = l2 < 1e-9 ? 0 : max(0, min(1, (p - a).dot(ab) / l2))
            let q = a + ab * t
            let d = q.distance(to: p)
            if d < best.d { best = (i, t, d) }
        }
        let a = pts[best.seg - 1], b = pts[best.seg]
        var out = [a + (b - a) * best.t]
        var left = lengthCm
        var i = best.seg
        while i < pts.count, left > 0 {
            let from = out.last!
            let to = pts[i]
            let l = from.distance(to: to)
            if l >= left {
                out.append(from + (to - from) * (left / max(l, 1e-9)))
                left = 0
            } else {
                out.append(to)
                left -= l
            }
            i += 1
        }
        return out.count >= 2 && (out.first!.distance(to: out.last!) > 1 || out.count > 2) ? out : []
    }
}
