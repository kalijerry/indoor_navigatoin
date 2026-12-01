import Foundation

/// Per-mode uncertainty for the initial phone-to-walk offset, not map alignment.
/// A missing spread means a uniform angle; a nil prior means no extra uncertainty.
struct WalkingDirectionPrior: Equatable {
    let centers: [Double]
    let spread: Double?

    func residual(quantile: Double, normal: Double) -> Double {
        guard let spread else { return (2 * quantile - 1) * Double.pi }
        let index = min(Int(quantile * Double(centers.count)), centers.count - 1)
        return centers[index] + normal * spread
    }
}

/// Session totals only, with no event timestamps or IMU samples.
public struct WalkingDirectionDiagnostics: Codable, Equatable {
    public fileprivate(set) var phoneOnlyRotations = 0
    /// Sum of absolute applied rotation and PCA corrections; excludes carry-mode seeding.
    public fileprivate(set) var totalOffsetChangeDeg = 0.0
    /// Ambiguous candidates currently never widen the spread.
    public fileprivate(set) var ambiguityWidenings = 0
    /// Mean magnitude over nonzero, applied PCA nudges (0 if none).
    public fileprivate(set) var meanPCANudgeDeg = 0.0

    public var line: String {
        String(format: "walking_direction: phone_only_rotations=%d total_offset_change_deg=%.3f ambiguity_widenings=%d mean_pca_nudge_deg=%.3f",
               phoneOnlyRotations, totalOffsetChangeDeg, ambiguityWidenings, meanPCANudgeDeg)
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
        let course: Double
        let preAxis: Double
        let preDuration: Double
        let sign: Double
        var lastTurning: Int64
        var angle: Double = 0
        var settled = false
        var post: [Stride] = []
    }

    // A complete gait stride (left-to-left or right-to-right) spans two step intervals.
    private static let intervalsPerSide = 4
    private static let minimumTurn = FusionMath.radians(45)
    private static let maximumTurn = FusionMath.radians(135)  // reject the undirected axis's U-turn alias
    private var north: FusionVec3?
    private var samples: [Sample] = []
    private var lastStep: Int64?
    private var lastFastYaw: Int64?
    private var recent: [Stride] = []
    private var rotation: Rotation?
    private var anchor = 0.0
    private var trim = 0.0
    private var lastPhoneYaw: Double?
    private var initialMode: CarryMode?
    private var initialCenter = 0.0
    private var priorMode: CarryMode?
    private var learnedRotation = false
    private var nudgeCount = 0
    private(set) var diagnostics = WalkingDirectionDiagnostics()
    private(set) var heading: Double?
    let uncertaintyRad: Double = 0  // don't perturb #109 for unconfirmed candidates
    private(set) var prior: WalkingDirectionPrior?
    private(set) var offset = 0.0

    mutating func resetHeading() {
        let saved = diagnostics, count = nudgeCount
        self = Self()
        diagnostics = saved
        nudgeCount = count
    }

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
            recent.removeAll(keepingCapacity: true)
            lastStep = nil
            samples.removeAll(keepingCapacity: true)
            north = nil
        }
        let rate = w.dot(up)
        let canObserve = lastStep.map { t - $0 <= 1200 } ?? false
        if !canObserve { rotation = nil }
        let course = previousYaw + anchor + trim
        if rotation == nil, canObserve, abs(rate) >= 1.30,
           let first = recent.first, lastFastYaw.map({ $0 <= first.start }) ?? true,
           let pre = recent.last, t - pre.end <= 750, let axis = pre.axis,
           abs(Self.axisDelta(axis, course)) <= FusionMath.radians(15),
           Self.stable(recent, reference: axis) {
            let duration = Double(recent.reduce(Int64(0)) { $0 + $1.duration }) / Double(recent.count)
            rotation = Rotation(start: t, yaw: previousYaw, course: course, preAxis: axis,
                                preDuration: duration, sign: rate > 0 ? 1 : -1, lastTurning: t)
        }
        if abs(rate) >= 1.30 { lastFastYaw = t }
        if var r = rotation {
            let signedRate = r.sign * rate
            if r.settled {
                if abs(rate) >= 1.30 || t - r.lastTurning > 4_800 { rotation = nil }
            } else if signedRate >= 0.35 && t - r.start <= 1_000 {
                r.angle += rate * dt
                r.lastTurning = t
                if abs(r.angle) > Self.maximumTurn { rotation = nil }
            } else if abs(rate) >= 0.35 {
                // Reversal or a drawn-out turn isn't a clean grip change.
                rotation = nil
            } else if t - r.lastTurning >= 160 {
                if abs(r.angle) >= Self.minimumTurn { r.settled = true }
                else { rotation = nil }
            }
            if rotation != nil { rotation = r }
        }

        record(sample: sample, up: up, forward: forward, gyro: w, rawYaw: rawYaw, dt: dt)
        if step {
            let now = stride(endingAt: t)
            lastStep = t
            if let now, let previous = recent.last, let axis = now.axis, let oldAxis = previous.axis,
               now.quality >= 0.55, previous.quality >= 0.55 {
                let consistency = max(0.0, 1 - abs(Self.axisDelta(axis, oldAxis)) / FusionMath.radians(15))
                let innovation = Self.axisDelta(axis, phoneYaw + anchor + trim)
                // The classifier can call normal handheld walking .bag; only pocket gets a nudge.
                if rotation == nil, mode == .pocket, abs(innovation) <= FusionMath.radians(25) {
                    // Unsigned PCA cannot pick a front/back branch. Tether its
                    // small correction to the carry/last-confirmed-turn anchor.
                    let excess = max(0.0, abs(innovation) - FusionMath.radians(3))
                    let correction = min(FusionMath.radians(0.25), 0.015 * consistency
                                         * min(now.quality, previous.quality) * excess)
                    let oldTrim = trim
                    let limit = FusionMath.radians(5)
                    trim = FusionMath.clamp(trim + (innovation < 0 ? -correction : correction), -limit, limit)
                    let applied = FusionMath.degrees(abs(trim - oldTrim))
                    if applied > 0 {
                        diagnostics.totalOffsetChangeDeg += applied
                        nudgeCount += 1
                        diagnostics.meanPCANudgeDeg += (applied - diagnostics.meanPCANudgeDeg) / Double(nudgeCount)
                    }
                }
            }
            if var r = rotation, t > r.start {
                if let now {
                    // Check every overlapping step, including those that straddle the gesture.
                    let lateral = now.mean.x * cos(r.course) - now.mean.y * sin(r.course)
                    if abs(lateral) >= 0.18 {
                        rotation = nil
                    } else if r.settled && now.start >= r.lastTurning {
                        let timing = abs(Double(now.duration) - r.preDuration) / r.preDuration
                        if let axis = now.axis, now.quality >= 0.70, timing <= 0.15,
                           abs(Self.axisDelta(axis, r.preAxis)) <= FusionMath.radians(9) {
                            r.post.append(now)
                            rotation = r
                            if r.post.count == Self.intervalsPerSide {
                                let change = FusionMath.wrapPi(phoneYaw - r.yaw)
                                if Self.stable(r.post, reference: r.preAxis),
                                   r.sign * change >= Self.minimumTurn,
                                   abs(change - r.angle) <= FusionMath.radians(15) {
                                    anchor = FusionMath.wrapPi(anchor - change)
                                    learnedRotation = true
                                    diagnostics.phoneOnlyRotations += 1
                                    diagnostics.totalOffsetChangeDeg += FusionMath.degrees(abs(change))
                                }
                                rotation = nil
                            }
                        } else {
                            rotation = nil
                        }
                    }
                } else {
                    rotation = nil
                }
            }
            appendInterval(now)
        }
        setHeading(phoneYaw)
    }

    private mutating func appendInterval(_ interval: Stride?) {
        guard let interval else { recent.removeAll(keepingCapacity: true); return }
        recent.append(interval)
        if recent.count > Self.intervalsPerSide { recent.removeFirst() }
    }

    private mutating func setHeading(_ phoneYaw: Double) {
        offset = anchor + trim
        heading = offset == 0 ? phoneYaw : FusionMath.wrapTwoPi(phoneYaw + offset)
    }

    private static func stable(_ strides: [Stride], reference: Double) -> Bool {
        guard strides.count == intervalsPerSide, let first = strides.first, let axis = first.axis else { return false }
        return strides.allSatisfy { stride in
            guard stride.quality >= 0.70, let observed = stride.axis else { return false }
            return abs(axisDelta(observed, reference)) <= FusionMath.radians(9)
                && abs(axisDelta(observed, axis)) <= FusionMath.radians(9)
        }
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
