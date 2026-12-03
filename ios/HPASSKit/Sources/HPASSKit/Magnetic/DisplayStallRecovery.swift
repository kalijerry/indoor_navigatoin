import Foundation

/// Extra guard for a report frozen by the strict geometry check. The timeout is
/// measured in walked distance and positive stride updates, not wall-clock time.
struct DisplayStallRecovery {
    static let minimumProgressCm = 30.0
    static let maximumCorrectionCm = 150.0
    static let nearbySupportCm = 60.0
    private var origin: Point2?
    private var blockedWalkCm = 0.0
    private var blockedSteps = 0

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
        return blockedWalkCm >= 300 && blockedSteps >= 4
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
        let p = weightedSum * (1 / nearby)
        let localSpread = nearbyParticles.reduce(0.0) { sum, item in
            let d = p.distance(to: item.point)
            return sum + item.weight * d * d
        } / nearby
        guard localSpread <= 45 * 45,
              report.distance(to: p) >= minimumProgressCm,
              report.distance(to: p) <= maximumCorrectionCm,
              contains(p), clear(report, p)
        else { return Posterior(exhausted: true) }
        // Keep a genuinely supported mode, excluding particles whose chord
        // from the new anchor would itself cross a wall. Do not add particles.
        let retained = nearbyParticles.filter { p.distance(to: $0.point) <= 90 && clear(p, $0.point) }
        guard retained.reduce(0.0, { $0 + $1.weight }) >= minimumRecoveryMass
        else { return Posterior(exhausted: true) }
        return Posterior(exhausted: true, point: p, retained: Set(retained.map(\.index)))
    }
}
