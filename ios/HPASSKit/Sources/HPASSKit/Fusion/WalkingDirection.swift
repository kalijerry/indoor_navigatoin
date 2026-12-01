import Foundation

/// Per-mode uncertainty for the initial phone-to-walk offset, not map alignment.
/// A missing spread means a uniform angle; a nil prior means no extra uncertainty.
struct WalkingDirectionPrior: Equatable {
    let centers: [Double]
    let spread: Double?

    func residual(quantile: Double, normal: Double) -> Double {
        guard let spread else { return (2 * quantile - 1) * .pi }
        let index = min(Int(quantile * Double(centers.count)), centers.count - 1)
        return centers[index] + normal * spread
    }
}

/// The particle filter keeps a draw coherent between updates of the same step.
public struct WalkingDirectionMotion {
    public let sigmaRad: Double
    public let stepCount: Int
    let prior: WalkingDirectionPrior?

    init(sigmaRad: Double, stepCount: Int, prior: WalkingDirectionPrior? = nil) {
        self.sigmaRad = sigmaRad
        self.stepCount = stepCount
        self.prior = prior
    }

    func merging(_ previous: Self?) -> Self {
        Self(sigmaRad: max(sigmaRad, previous?.sigmaRad ?? 0), stepCount: stepCount, prior: prior)
    }
}

/// #109 supplies the phone yaw. The gyro-transported frame below is *only*
/// for comparing undirected gait axes; it never replaces the phone heading.
struct WalkingDirectionEstimator {
    private struct Sample {
        let t: Int64
        let a: FusionVec3
    }

    private struct Stride {
        let start: Int64
        let end: Int64
        let axis: Double?
        let quality: Double
        let mean: FusionVec3

        var duration: Int64 { end - start }
    }

    private struct Rotation {
        let start: Int64
        let yaw: Double
        let pre: Stride?
        let sign: Double
        var lastTurning: Int64
        var angle = 0.0
        var confirmed = false
        var bodyTurn = false
    }

    private var north: FusionVec3?
    private var samples: [Sample] = []
    private var lastStep: Int64?
    private var before: Stride?
    private var rotation: Rotation?
    private var anchor = 0.0
    private var trim = 0.0
    private var lastPhoneYaw: Double?
    private var initialMode: CarryMode?
    private var initialCenter = 0.0
    private var priorMode: CarryMode?
    private var learnedRotation = false
    private(set) var heading: Double?
    private(set) var uncertaintyRad = 0.0
    private(set) var prior: WalkingDirectionPrior?
    private(set) var offset = 0.0

    mutating func update(sample: IMUSample, up: FusionVec3, forward: FusionVec3,
                         gyro: FusionVec3, rawYaw: Double, phoneYaw: Double,
                         mode: CarryMode, parameters: CarryMotionParameters,
                         dt: Double, step: Bool) {
        let t = sample.tMs
        let previousYaw = lastPhoneYaw ?? phoneYaw
        lastPhoneYaw = phoneYaw
        // A first stable carry label can seed the state. Later labels must not
        // erase an observed rotation or pick the sign of a multimodal prior.
        if mode.isCarryPosture, mode != priorMode, initialMode != nil || learnedRotation || rotation == nil {
            let centers = parameters.headingCentersDeg.map { FusionMath.radians($0) }
            if initialMode == nil && !learnedRotation {
                initialMode = mode
                if !mode.hasGeometricHeading, centers.count == 1, parameters.headingSpreadDeg != nil {
                    initialCenter = centers[0]
                    anchor = initialCenter
                }
            }
            priorMode = mode
            if mode.hasGeometricHeading {
                prior = nil   // no extra particle jitter in the #109 hand-held case
            } else if let spread = parameters.headingSpreadDeg, !centers.isEmpty {
                let residual = centers.map { FusionMath.wrapPi($0 - (mode == initialMode ? initialCenter : 0)) }
                prior = WalkingDirectionPrior(centers: residual, spread: FusionMath.radians(spread))
            } else {
                prior = WalkingDirectionPrior(centers: [], spread: nil)
            }
        }
        let w = gyro.norm.isFinite ? gyro : .zero
        // A gap cannot be part of a continuous yaw gesture or stride.
        if let last = samples.last, t - last.t > 100 {
            rotation = nil
            before = nil
            lastStep = nil
            samples.removeAll(keepingCapacity: true)
            north = nil
        }
        let rate = w.dot(up)
        let canObserve = lastStep.map { t - $0 <= 1200 } ?? false
        if !canObserve { rotation = nil }
        if rotation == nil, canObserve, abs(rate) >= 1.30 {
            let course = previousYaw + anchor + trim
            let pre = before.flatMap { stride -> Stride? in
                guard t - stride.end <= 750, stride.quality >= 0.70, let axis = stride.axis,
                      abs(Self.axisDelta(axis, course)) <= FusionMath.radians(15) else { return nil }
                return stride
            }
            rotation = Rotation(start: t, yaw: previousYaw,
                                pre: pre, sign: rate > 0 ? 1 : -1, lastTurning: t)
        }
        if var r = rotation {
            if r.sign * rate >= 0.35 {
                r.angle += rate * dt
                r.lastTurning = t
            } else if r.sign * rate <= -0.35 {
                // Reversal before settling looks like hand sway, not a grip change.
                rotation = nil
            }
            if rotation != nil { rotation = r }
        }

        record(sample: sample, up: up, forward: forward, gyro: w, rawYaw: rawYaw, dt: dt)
        if step {
            let now = stride(endingAt: t)
            lastStep = t
            if let now, let previous = before, let axis = now.axis, let oldAxis = previous.axis,
               now.quality >= 0.55, previous.quality >= 0.55 {
                let consistency = max(0, 1 - abs(Self.axisDelta(axis, oldAxis)) / FusionMath.radians(15))
                let innovation = Self.axisDelta(axis, phoneYaw + anchor + trim)
                if rotation == nil, abs(innovation) <= FusionMath.radians(25) {
                    // Unsigned PCA cannot pick a front/back branch. Tether its
                    // small correction to the carry/last-confirmed-turn anchor.
                    let excess = max(0, abs(innovation) - FusionMath.radians(3))
                    let correction = min(FusionMath.radians(0.25), 0.015 * consistency
                                         * min(now.quality, previous.quality) * excess)
                    let limit = FusionMath.radians(mode.hasGeometricHeading || mode == .unknown ? 1 : 5)
                    trim = FusionMath.clamp(trim + (innovation < 0 ? -correction : correction), -limit, limit)
                }
                if var r = rotation, let pre = r.pre, let preAxis = pre.axis,
                   now.end - r.start >= 180 {
                    let change = abs(Self.axisDelta(axis, preAxis))
                    let course = r.yaw + anchor + trim + 0.5 * FusionMath.wrapPi(phoneYaw - r.yaw)
                    let inward = r.sign * (now.mean.x * cos(course) - now.mean.y * sin(course))
                    let timing = abs(Double(now.duration - pre.duration)) / Double(pre.duration)
                    if change >= FusionMath.radians(18) || inward >= 0.30 || timing >= 0.25 {
                        r.bodyTurn = true   // a veto, never overwrite the normal yaw with the gait axis
                    }
                    if !r.bodyTurn, abs(r.angle) >= FusionMath.radians(22), now.quality >= 0.70,
                       change <= FusionMath.radians(9), inward < 0.18, timing <= 0.15 {
                        r.confirmed = true
                    }
                    rotation = r
                }
            }
            before = now
        }

        let nominal = anchor + trim
        offset = nominal
        uncertaintyRad = 0
        if let r = rotation {
            let change = FusionMath.wrapPi(phoneYaw - r.yaw)
            let finished = t - r.lastTurning >= 320 || t - r.start >= 1400
            if r.confirmed && !r.bodyTurn {
                // Cancel in the filtered-yaw frame, including its settling tail.
                offset = nominal - change
                if finished {
                    anchor = FusionMath.wrapPi(anchor - change)
                    learnedRotation = true
                }
            } else if !r.bodyTurn, !finished, abs(r.angle) >= FusionMath.radians(12) {
                // Transient midpoint only; the offset state is not changed.
                // Cover both interpretations with the same particle spread that
                // is already consumed by the wall/magnetic likelihood path.
                // Without a trustworthy pre-turn axis, retain #109 as the
                // center and widen enough to also cover the held-course case.
                let half = r.pre == nil ? 0 : 0.5 * change
                heading = FusionMath.wrapTwoPi(phoneYaw + offset - half)
                uncertaintyRad = min(FusionMath.radians(100), max(FusionMath.radians(40), abs(change - half)))
                return
            }
            if finished { rotation = nil }
        }
        heading = FusionMath.wrapTwoPi(phoneYaw + offset)
    }

    /// Shortest angle to an axis (modulo π), relative to the existing offset.
    private static func axisDelta(_ angle: Double, _ reference: Double) -> Double {
        0.5 * FusionMath.wrapPi(2 * (angle - reference))
    }

    private mutating func record(sample: IMUSample, up: FusionVec3, forward: FusionVec3,
                                 gyro: FusionVec3, rawYaw: Double, dt: Double) {
        let f = forward.horizontal(up: up).normalized
        var n: FusionVec3
        if let old = north {
            n = old
            let speed = gyro.norm
            if speed > 1e-8 {
                let axis = gyro * (1 / speed)
                let turn = -speed * dt
                n = old * cos(turn) + axis.cross(old) * sin(turn)
                    + axis * (axis.dot(old) * (1 - cos(turn)))
            }
            n = n.horizontal(up: up).normalized
        } else {
            n = f * cos(rawYaw) - up.cross(f) * sin(rawYaw)
        }
        guard n.norm > 0.9 else { return }
        north = n
        let east = up.cross(n)
        let a = FusionVec3(sample.ax, sample.ay, sample.az)
        let t = sample.tMs
        samples.append(Sample(t: t, a: FusionVec3(a.dot(east), a.dot(n), 0)))
        if let i = samples.firstIndex(where: { t - $0.t <= 1300 }), i > 0 { samples.removeFirst(i) }
        if samples.count > 256 { samples.removeFirst(samples.count - 256) }
    }

    private func stride(endingAt t: Int64) -> Stride? {
        guard let start = lastStep, (280...1200).contains(t - start) else { return nil }
        let rows = samples.filter { $0.t > start && $0.t <= t }
        guard rows.count >= 9 else { return nil }
        var previous = start
        var sum = FusionVec3.zero
        for row in rows {
            guard row.t - previous <= 100 else { return nil }
            previous = row.t
            sum = sum + row.a
        }
        let mean = sum * (1 / Double(rows.count))
        var c = FusionVec3.zero, s = FusionVec3.zero
        for row in rows {
            let phase = 2 * Double.pi * Double(row.t - start) / Double(t - start)
            let a = row.a - mean
            c = c + a * cos(phase)
            s = s + a * sin(phase)
        }
        let norm = 2 / Double(rows.count)
        let xx = (c.x * c.x + s.x * s.x) * norm * norm
        let yy = (c.y * c.y + s.y * s.y) * norm * norm
        let xy = (c.x * c.y + s.x * s.y) * norm * norm
        let power = xx + yy
        let quality = power >= 0.16 ? hypot(yy - xx, 2 * xy) / power : 0
        let axis = quality >= 0.35 ? 0.5 * atan2(2 * xy, yy - xx) : nil
        return Stride(start: start, end: t, axis: axis, quality: quality, mean: mean)
    }
}
