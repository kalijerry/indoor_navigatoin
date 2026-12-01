import Foundation

/// PDR course residual for the particle filter. Keep each particle's draw coherent
/// between updates of the same step, rather than injecting white position noise.
public struct WalkingDirectionMotion {
    public let sigmaRad: Double
    public let stepCount: Int

    func merging(_ previous: Self?) -> Self {
        Self(sigmaRad: max(sigmaRad, previous?.sigmaRad ?? 0), stepCount: stepCount)
    }
}

/// Walk course in a gravity-aligned, gyro-transported local frame (no compass).
/// Absolute alignment of this frame with the map belongs to the localizer.
struct WalkingDirectionEstimator {
    private struct Sample {
        let t: Int64
        let a: FusionVec3
    }
    private struct Harmonic {
        let c: FusionVec3
        let s: FusionVec3
    }
    private struct Observation {
        let heading: Double
        let quality: Double
    }

    private var north: FusionVec3?
    private var seed: Double = 0
    private var samples: [Sample] = []
    private var previous: Harmonic?
    private var lastStep: Int64?
    private var lastGood: Int64?
    private var pending: Double?
    private var gyroTurn = 0.0
    private var gyroTravel = 0.0
    private var sigma = 100.0
    private(set) var phoneYaw: Double?
    private(set) var offset: Double?
    private(set) var uncertaintyRad = FusionMath.radians(100)

    var heading: Double? {
        if let yaw = phoneYaw, let o = offset { return FusionMath.wrapTwoPi(yaw + o) }
        return north != nil ? seed : nil
    }

    mutating func update(sample: IMUSample, up: FusionVec3, forward: FusionVec3,
                         gyro: FusionVec3, seedHeading: Double, dt: Double, step: Bool) {
        let f = forward.horizontal(up: up).normalized
        guard f.norm > 0.9, up.norm > 0.9 else { return }
        let w = gyro.norm.isFinite ? gyro : .zero
        var n: FusionVec3
        if let previousNorth = north {
            // Fixed world axis expressed in the current device frame: rotate by
            // minus the full body-frame gyro, then re-level with measured gravity.
            n = previousNorth
            let speed = w.norm
            if speed > 1e-8 {
                let axis = w * (1 / speed)
                let turn = -speed * dt
                n = n * cos(turn) + axis.cross(n) * sin(turn)
                    + axis * (axis.dot(n) * (1 - cos(turn)))
            }
            n = n.horizontal(up: up).normalized
            guard n.norm > 0.9 else { return }
        } else {
            seed = seedHeading
            n = f * cos(seedHeading) - up.cross(f) * sin(seedHeading)
        }
        north = n
        let east = up.cross(n)
        let yaw = atan2(f.dot(east), f.dot(n))
        if let oldYaw = phoneYaw, let o = offset {
            // Hold the walk course while the phone rotates; do not assume a
            // body turn before the stride supplies independent evidence.
            offset = FusionMath.wrapPi(o - FusionMath.wrapPi(yaw - oldYaw))
        }
        phoneYaw = yaw
        let d = w.dot(up) * dt
        gyroTurn += d
        gyroTravel += abs(d)

        let a = FusionVec3(sample.ax, sample.ay, sample.az)
        let t = sample.tMs
        samples.append(Sample(t: t, a: FusionVec3(a.dot(east), a.dot(n), a.dot(up))))
        // Bounded both in time and sample count (normally ~65 rows at 50 Hz).
        if let i = samples.firstIndex(where: { t - $0.t <= 1300 }), i > 0 { samples.removeFirst(i) }
        if samples.count > 256 { samples.removeFirst(samples.count - 256) }

        if step {
            let (obs, mean, duration) = observation(at: t)
            lastStep = t
            if offset != nil, let course = heading {
                track(t: t, course: course, observation: obs, mean: mean, duration: duration)
            } else if let obs = obs {
                if let p = pending, abs(FusionMath.wrapPi(obs.heading - p)) < FusionMath.radians(40) {
                    accept(t: t, course: p + 0.5 * FusionMath.wrapPi(obs.heading - p), quality: obs.quality)
                } else {
                    pending = obs.heading
                }
            } else {
                pending = nil
            }
            gyroTurn = 0
            gyroTravel = 0
        }
        let stale = lastGood.map { Double(t - $0) / 1000 } ?? .infinity
        var spread = min(100, sigma + 30 * max(0, stale - 0.6))
        if pending != nil { spread = max(spread, 55) }
        if abs(gyroTurn) >= FusionMath.radians(20), abs(gyroTurn) >= 0.7 * gyroTravel {
            spread = max(spread, 40)   // not yet known whether the course or the grip changed
        }
        uncertaintyRad = FusionMath.radians(spread)
    }

    private mutating func accept(t: Int64, course: Double, quality: Double) {
        guard let yaw = phoneYaw else { return }
        offset = FusionMath.wrapPi(course - yaw)
        lastGood = t
        pending = nil
        sigma = 8 + 25 * (1 - quality)
    }

    private mutating func track(t: Int64, course: Double, observation: Observation?,
                                mean: FusionVec3, duration: Double) {
        let d = observation.map { FusionMath.wrapPi($0.heading - course) } ?? 0
        let mid = course + 0.5 * gyroTurn
        let error = FusionMath.wrapPi(d - 0.5 * gyroTurn)
        let gaitTurn = observation != nil && abs(d) >= FusionMath.radians(10) && d * gyroTurn > 0
            && abs(error) < min(0.75 * abs(d), FusionMath.radians(35))
        let straightGait = (observation?.quality ?? 0) >= 0.55 && abs(d) <= FusionMath.radians(15)
        let inward = (mean.x * cos(mid) - mean.y * sin(mid)) * (gyroTurn >= 0 ? 1 : -1)
        let turn = abs(gyroTurn)
        let turning = duration > 0 && turn >= FusionMath.radians(12) && turn <= FusionMath.radians(135)
            && turn >= 0.7 * gyroTravel
            && (gaitTurn || (!straightGait && inward >= max(0.30, 0.30 * turn / duration)))
        if turning {
            // Both phone and course turn: the carry offset survives (apart from
            // a small correction from the gait measurement at ~step midpoint).
            accept(t: t, course: course + gyroTurn + (gaitTurn ? 0.15 * error : 0),
                   quality: gaitTurn ? (observation?.quality ?? 0.20) : 0.20)
        } else if let obs = observation {
            if abs(d) <= FusionMath.radians(45) {
                accept(t: t, course: course + 0.22 * d, quality: obs.quality)
            } else if let p = pending, abs(FusionMath.wrapPi(obs.heading - p)) < FusionMath.radians(40) {
                accept(t: t, course: course + 0.75 * d, quality: obs.quality)
            } else {
                pending = obs.heading
            }
        } else {
            pending = nil
        }
    }

    private mutating func observation(at t: Int64) -> (Observation?, FusionVec3, Double) {
        let old = previous
        previous = nil
        guard let start = lastStep, (280...1200).contains(t - start) else { return (nil, .zero, 0) }
        let window = samples.filter { $0.t > start && $0.t <= t }
        guard window.count >= 9 else { return (nil, .zero, 0) }
        var prev = start
        var sum = FusionVec3.zero
        for row in window {
            guard row.t - prev <= 100 else { return (nil, .zero, 0) }
            prev = row.t
            sum = sum + row.a
        }
        let mean = sum * (1 / Double(window.count))
        let period = Double(t - start)
        var c = FusionVec3.zero, s = FusionVec3.zero
        for row in window {
            let phase = 2 * Double.pi * Double(row.t - start) / period
            let a = row.a - mean
            c = c + a * cos(phase)
            s = s + a * sin(phase)
        }
        let norm = 2 / Double(window.count)
        let harmonic = Harmonic(c: c * norm, s: s * norm)
        previous = harmonic
        let duration = period / 1000
        guard var now = Self.directed(harmonic) else { return (nil, mean, duration) }
        // Blend the two feet of the stride only when they agree; do not average
        // across corners or choose a direction from a circular horizontal signal.
        if let old = old, let before = Self.directed(old) {
            let d = FusionMath.wrapPi(now.heading - before.heading)
            if abs(d) <= FusionMath.radians(35) {
                now = Observation(heading: FusionMath.wrapPi(now.heading - 0.35 * d),
                                  quality: (now.quality + before.quality) / 2)
            }
        }
        return (now, mean, duration)
    }

    private static func directed(_ h: Harmonic) -> Observation? {
        let c = h.c, s = h.s
        let xx = c.x * c.x + s.x * s.x
        let yy = c.y * c.y + s.y * s.y
        let xy = c.x * c.y + s.x * s.y
        let power = xx + yy
        guard power >= 0.16 else { return nil }
        let separation = hypot(yy - xx, 2 * xy) / power
        guard separation >= 0.35 else { return nil }
        let axial = 0.5 * atan2(2 * xy, yy - xx)
        // Quadrature of the forward/vertical fundamental in this IMU convention.
        // Its sign is a gait heuristic, not a universal carry/posture invariant.
        let denom = max(1e-9, hypot(c.z, s.z) * power.squareRoot())
        let x = (s.z * c.x - c.z * s.x) / denom
        let y = (s.z * c.y - c.z * s.y) / denom
        let signed = x * sin(axial) + y * cos(axial)
        guard abs(signed) >= 0.16 else { return nil }
        let angle = axial + (signed < 0 ? .pi : 0)
        let error = FusionMath.wrapPi(atan2(x, y) - angle)
        guard abs(error) <= FusionMath.radians(50) else { return nil }
        return Observation(heading: FusionMath.wrapPi(angle + 0.8 * error),
                           quality: min(1, separation * abs(signed)))
    }
}
