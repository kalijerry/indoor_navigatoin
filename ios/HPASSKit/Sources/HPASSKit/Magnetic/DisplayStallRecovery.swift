import Foundation

/// Extra guard for a report frozen by the strict geometry check. The timeout is
/// measured in walked distance and positive stride updates, not wall-clock time.
struct DisplayStallRecovery {
    static let minimumProgressCm = 30.0
    static let maximumCorrectionCm = 150.0
    static let nearbySupportCm = 60.0
    static let timeoutWalkCm = 150.0
    static let timeoutSteps = 3
    private var origin: Point2?
    private var blockedWalkCm = 0.0
    private var blockedSteps = 0

    var waitingForStride: Bool { origin != nil }

    struct Posterior {
        var exhausted = false
        var point: Point2?
        var retained: Set<Int> = []
    }

    mutating func observe(at position: Point2, walkedCm: Double, rejected: Bool, exhausted: Bool) -> Bool {
        guard rejected && exhausted else { self = Self(); return false }
        guard walkedCm.isFinite && walkedCm > 0 else { return false }
        if let origin, origin.distance(to: position) >= Self.minimumProgressCm { self = Self() }
        if origin == nil { origin = position }
        blockedWalkCm += walkedCm
        blockedSteps += 1
        return blockedWalkCm >= Self.timeoutWalkCm && blockedSteps >= Self.timeoutSteps
    }

    /// Project only into a compact, positively supported, locally reachable
    /// cloud. Both each input and the resulting centroid must pass strict
    /// geometry; averaging two valid points can still yield an invalid chord.
    static func posterior(around report: Point2, particles: [(Point2, Double)],
                          contains: (Point2) -> Bool, clear: (Point2, Point2) -> Bool,
                          minimumLocalMass: Double) -> Posterior {
        var total = 0.0, home = 0.0, nearby = 0.0
        var weightedSum = Point2.zero
        var nearbyParticles: [(index: Int, point: Point2, weight: Double)] = []
        for (i, particle) in particles.enumerated() {
            let (p, w) = particle
            guard w.isFinite && w > 0 else { continue }
            total += w
            let d = report.distance(to: p)
            guard d <= maximumCorrectionCm, contains(p), clear(report, p) else { continue }
            if d <= nearbySupportCm {
                home += w
            } else {
                nearby += w
                weightedSum = weightedSum + p * w
                nearbyParticles.append((i, p, w))
            }
        }
        guard total > 0, home < total * minimumLocalMass else { return Posterior() }
        let minimumRecoveryMass = total * 0.25
        guard nearby >= minimumRecoveryMass else { return Posterior(exhausted: true) }
        func compactMode(_ points: [(index: Int, point: Point2, weight: Double)],
                         center: Point2, mass: Double) -> Posterior? {
            let spread = points.reduce(0.0) { sum, item in
                let d = center.distance(to: item.point)
                return sum + item.weight * d * d
            } / mass
            guard spread <= 45 * 45,
                  report.distance(to: center) >= minimumProgressCm,
                  report.distance(to: center) <= maximumCorrectionCm,
                  contains(center), clear(report, center) else { return nil }
            // A centroid can land in a wall even when both source clusters
            // are reachable. Retain only verified chords from the new anchor.
            let kept = points.filter { center.distance(to: $0.point) <= 90 && clear(center, $0.point) }
            guard kept.reduce(0.0, { $0 + $1.weight }) >= minimumRecoveryMass else { return nil }
            return Posterior(exhausted: true, point: center, retained: Set(kept.map(\.index)))
        }
        if let mode = compactMode(nearbyParticles, center: weightedSum * (1 / nearby), mass: nearby) { return mode }

        // Recover a dominant compact mode when averaging it with a weaker
        // shoulder would place the report against an obstacle. A deterministic
        // local bin proposes the mode; geometry and mass still decide.
        struct Bin: Hashable { let x: Int; let y: Int }
        var bins: [Bin: (mass: Double, sum: Point2)] = [:]
        for sample in nearbyParticles {
            let q = sample.point - report
            let b = Bin(x: Int(floor(q.x / 45)), y: Int(floor(q.y / 45)))
            let prev = bins[b] ?? (0, .zero)
            bins[b] = (prev.mass + sample.weight, prev.sum + sample.point * sample.weight)
        }
        guard let peak = bins.max(by: { a, b in
            if a.value.mass != b.value.mass { return a.value.mass < b.value.mass }
            return (a.key.x, a.key.y) > (b.key.x, b.key.y)
        })?.value else { return Posterior(exhausted: true) }
        let seed = peak.sum * (1 / peak.mass)
        let mode = nearbyParticles.filter { $0.point.distance(to: seed) <= 45 }
        let mass = mode.reduce(0.0) { $0 + $1.weight }
        // Do not choose between similarly supported reachable directions.
        guard mass >= minimumRecoveryMass, mass >= 2 * (nearby - mass)
        else { return Posterior(exhausted: true) }
        let center = mode.reduce(Point2.zero) { $0 + $1.point * $1.weight } * (1 / mass)
        return compactMode(mode, center: center, mass: mass) ?? Posterior(exhausted: true)
    }
}
