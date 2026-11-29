import Foundation

/// Fits a fixed device-frame hard-iron bias from revisits with different phone tilts.
/// A separate field can exist at every place. Neither absolute yaw nor a known field strength is required.
public enum SamePlaceBiasCalibration {
    public enum Reason: String, Codable {
        case accepted
        case insufficientObservations
        case insufficientHoldout
        case poorConditioning
        case unstableFit
        case implausibleField
        case heldOutResidual
        case heldOutRegression
    }

    public struct GroupReport: Codable {
        public let sessions: Int
        public var candidatePairs = 0
        public var withinSessionPairs = 0
        public var crossSessionPairs = 0
        public var supportPlaces = 0
        public var heldOutPlaces = 0
        public var heldOutCrossSessionPlaces = 0
        public var conditionRatio: Double?
        public var baselineMedianUT: Double?
        public var correctedMedianUT: Double?
        public var correctedP90UT: Double?
        public var reason: Reason = .insufficientObservations
    }

    public struct Report: Codable {
        public let attemptedSessions: Int
        public let appliedSessions: Int
        public let groups: [GroupReport]
    }

    struct Observation {
        let session: Int
        let tMs: Int64
        let p: Point2
        let heightCm: Double?
        let raw: FusionVec3
        let up: FusionVec3
    }

    struct Input {
        let index: Int
        let device: String?
        let observations: [Observation]
        let baseline: FusionVec3?
    }

    private enum DeviceGroup: Hashable {
        case known(String)
        case session(Int)
    }

    private struct Cell: Hashable, Comparable {
        let x: Int
        let y: Int

        init(_ p: Point2, side: Double) {
            x = Int(floor(p.x / side))
            y = Int(floor(p.y / side))
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.x != rhs.x { return lhs.x < rhs.x }
            return lhs.y < rhs.y
        }

        var heldOut: Bool { (x + 2 * y).isMultiple(of: 4) }
    }

    private struct Pair {
        let a: Observation
        let b: Observation
        let score: Double

        var center: Point2 { (a.p + b.p) * 0.5 }

        func residual(_ first: FusionVec3, _ second: FusionVec3) -> Double {
            let m = a.raw - first
            let n = b.raw - second
            return hypot(m.norm - n.norm, m.dot(a.up) - n.dot(b.up))
        }

        func involves(_ session: Int) -> Bool { a.session == session || b.session == session }
    }

    private struct Place {
        let pairs: [Pair]
        var center: Point2 { pairs[0].center }
        var heldOut: Bool { Cell(center, side: 240).heldOut }
    }

    static func fit(_ inputs: [Input], canPair: (Point2, Point2) -> Bool) -> (Report, [Int: FusionVec3]) {
        // An empty, missing, or historical device label cannot identify the physical sensor.
        let grouped = Dictionary(grouping: inputs) { input -> DeviceGroup in
            guard let id = input.device, id.utf8.count == 64,
                  id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                return .session(input.index)
            }
            return .known(id)
        }
        let groups = grouped.values.sorted { $0[0].index < $1[0].index }
        var diagnostics: [GroupReport] = []
        var accepted: [Int: FusionVec3] = [:]
        for group in groups {
            let (report, biases) = fitGroup(group, canPair: canPair)
            diagnostics.append(report)
            accepted.merge(biases, uniquingKeysWith: { current, _ in current })
        }
        return (Report(attemptedSessions: inputs.count, appliedSessions: accepted.count, groups: diagnostics), accepted)
    }

    private static func pairPlaces(_ observations: [Observation],
                                   canPair: (Point2, Point2) -> Bool) -> ([Place], within: Int, across: Int) {
        let radius = 35.0
        var neighbors: [Cell: [Observation]] = [:]
        var byPlace: [Cell: [Pair]] = [:]
        var within = 0
        var across = 0
        for current in observations {
            let key = Cell(current.p, side: radius)
            let block = Cell(current.p, side: 240)
            for dx in -1...1 {
                for dy in -1...1 {
                    let neighbor = Cell(Point2(Double(key.x + dx) * radius, Double(key.y + dy) * radius), side: radius)
                    for old in neighbors[neighbor] ?? [] {
                        if current.session == old.session && abs(Double(current.tMs) - Double(old.tMs)) < 1_500 { continue }
                        // ARKit vertical origins are local to each recording.
                        if current.session == old.session, let a = current.heightCm, let b = old.heightCm, abs(a - b) > 35 { continue }
                        let distance = current.p.distance(to: old.p)
                        let tilt = (current.up - old.up).norm
                        guard distance <= radius, tilt >= 0.22, Cell(old.p, side: 240) == block,
                              canPair(current.p, old.p) else { continue }
                        if current.session == old.session { within += 1 } else { across += 1 }
                        let pair = Pair(a: current, b: old, score: min(tilt, 1) - 0.6 * distance / radius)
                        let place = Cell(pair.center, side: 120)
                        var kept = byPlace[place] ?? []
                        // A burst in one posture should not crowd out pairs from another visit.
                        if let i = kept.firstIndex(where: {
                            $0.a.session == pair.a.session && $0.b.session == pair.b.session
                                && ($0.a.up - pair.a.up).norm < 0.18 && ($0.b.up - pair.b.up).norm < 0.18
                        }) {
                            if pair.score > kept[i].score { kept[i] = pair }
                        } else {
                            kept.append(pair)
                        }
                        byPlace[place] = Array(kept.sorted(by: { $0.score > $1.score }).prefix(4))
                    }
                }
            }
            var kept = neighbors[key] ?? []
            let comparable = kept.indices.filter { kept[$0].session == current.session }
            if !comparable.contains(where: {
                (kept[$0].up - current.up).norm < 0.10 && current.p.distance(to: kept[$0].p) < 12
            }) {
                // Keep a bounded set of poses in each small spatial bin per session.
                if comparable.count < 16 {
                    kept.append(current)
                    neighbors[key] = kept
                }
            }
        }
        return (byPlace.keys.sorted().compactMap { byPlace[$0].map { Place(pairs: $0) } }, within, across)
    }

    private static func fitGroup(_ inputs: [Input], canPair: (Point2, Point2) -> Bool) -> (GroupReport, [Int: FusionVec3]) {
        var report = GroupReport(sessions: inputs.count)
        let observations = inputs.flatMap(\.observations).sorted { $0.tMs < $1.tMs }
        let (places, within, across) = pairPlaces(observations, canPair: canPair)
        report.candidatePairs = within + across
        report.withinSessionPairs = within
        report.crossSessionPairs = across
        report.supportPlaces = places.count
        let initialHeldOut = places.filter(\.heldOut)
        report.heldOutPlaces = initialHeldOut.count
        guard places.count >= 10 else { return (report, [:]) }

        // Calibrate only sessions independently represented in held-out places.
        let validatedSessions = Set(inputs.map(\.index).filter { index in
            initialHeldOut.lazy.filter { place in place.pairs.contains { $0.involves(index) } }.prefix(2).count == 2
        })
        func supported(_ places: [Place]) -> [Place] {
            places.compactMap { place in
                let pairs = place.pairs.filter { validatedSessions.contains($0.a.session) && validatedSessions.contains($0.b.session) }
                return pairs.isEmpty ? nil : Place(pairs: pairs)
            }
        }
        let heldOut = supported(initialHeldOut)
        let fitPlaces = supported(places.filter { !$0.heldOut }).filter { place in
            !heldOut.contains { $0.center.distance(to: place.center) < 120 }
        }
        report.heldOutPlaces = heldOut.count
        report.heldOutCrossSessionPlaces = heldOut.filter { place in place.pairs.contains { $0.a.session != $0.b.session } }.count
        guard heldOut.count >= 3, fitPlaces.count >= 6 else {
            report.reason = .insufficientHoldout
            return (report, [:])
        }

        let baseline = Dictionary(uniqueKeysWithValues: inputs.compactMap { input in
            input.baseline.flatMap { $0.norm.isFinite ? (input.index, $0) : nil }
        })
        let origin = fitPlaces[0].pairs[0].a.raw
        func solve(_ places: [Place], startingAt seed: FusionVec3?, robust: Bool) -> (FusionVec3?, Double?) {
            var matrix = Array(repeating: [0.0, 0.0, 0.0], count: 3)
            var rhs = [0.0, 0.0, 0.0]
            func add(_ row: FusionVec3, _ value: Double, _ w: Double) {
                let r = [row.x, row.y, row.z]
                for i in 0..<3 {
                    rhs[i] += w * r[i] * value
                    for j in 0..<3 { matrix[i][j] += w * r[i] * r[j] }
                }
            }
            for place in places {
                for pair in place.pairs {
                    let p = pair.a
                    let q = pair.b
                    let first = p.raw - origin
                    let second = q.raw - origin
                    // |m-b|² equality is linear after cancellation. Scale into µT to balance it with signed vertical.
                    let scale = seed.map { max(30, (p.raw - $0).norm + (q.raw - $0).norm) } ?? 100
                    let err = seed.map { pair.residual($0, $0) } ?? 0
                    let weight = (robust ? min(1, 3 / max(err, 3)) : 1) / Double(place.pairs.count)
                    add((first - second) * (2 / scale), (first - second).dot(first + second) / scale, weight)
                    add(p.up - q.up, first.dot(p.up) - second.dot(q.up), weight)
                }
            }
            let eigen = eigenvalues(matrix)
            let ratio = eigen[2] > 0 ? max(0, eigen[0]) / eigen[2] : 0
            guard ratio >= 0.02, eigen[0] / Double(places.count) >= 0.015,
                  let x = HardIronCalibration.solveLinear(matrix, rhs), x.allSatisfy(\.isFinite) else { return (nil, ratio) }
            return (origin + FusionVec3(x[0], x[1], x[2]), ratio)
        }

        let (initial, condition) = solve(fitPlaces, startingAt: nil, robust: false)
        report.conditionRatio = condition
        guard var bias = initial else {
            report.reason = .poorConditioning
            return (report, [:])
        }
        for _ in 0..<5 {
            guard let refined = solve(fitPlaces, startingAt: bias, robust: true).0 else {
                report.reason = .unstableFit
                return (report, [:])
            }
            bias = refined
        }
        let estimate = bias
        let inliers = fitPlaces.compactMap { place -> Place? in
            let kept = place.pairs.filter { $0.residual(estimate, estimate) <= 7 }
            return kept.isEmpty ? nil : Place(pairs: kept)
        }
        guard inliers.count >= max(6, (3 * fitPlaces.count + 3) / 4) else {
            report.reason = .unstableFit
            return (report, [:])
        }
        let (clean, cleanCondition) = solve(inliers, startingAt: estimate, robust: true)
        report.conditionRatio = cleanCondition
        guard let clean, (clean - estimate).norm <= 4 else {
            report.reason = .unstableFit
            return (report, [:])
        }

        let scored = heldOut.flatMap(\.pairs)
        let candidate = heldOut.map { percentile($0.pairs.map { $0.residual(clean, clean) }, 0.5) }
        let legacy = heldOut.compactMap { place -> Double? in
            let comparable = place.pairs.filter { baseline[$0.a.session] != nil && baseline[$0.b.session] != nil }
            guard !comparable.isEmpty else { return nil }
            return percentile(comparable.map { $0.residual(baseline[$0.a.session]!, baseline[$0.b.session]!) }, 0.5)
        }
        let median = percentile(candidate, 0.5)
        let p90 = percentile(candidate, 0.9)
        report.correctedMedianUT = median
        report.correctedP90UT = p90
        report.baselineMedianUT = legacy.isEmpty ? nil : percentile(legacy, 0.5)
        guard median <= 3, p90 <= 6 else {
            report.reason = .heldOutResidual
            return (report, [:])
        }

        let applied = Set(scored.flatMap { [$0.a.session, $0.b.session] })
        guard !applied.isEmpty, applied.allSatisfy({ index in
            heldOut.lazy.filter { $0.pairs.contains { $0.involves(index) } }.prefix(2).count == 2
                && inliers.contains { $0.pairs.contains { $0.involves(index) } }
        }) else {
            report.reason = .insufficientHoldout
            return (report, [:])
        }
        for input in inputs where applied.contains(input.index) {
            let fields = input.observations.map { ($0.raw - clean).norm }
            let plausibleCount = fields.filter { (10...140).contains($0) }.count
            guard HardIronCheck.plausibleUT.contains(percentile(fields, 0.5)), plausibleCount * 5 >= fields.count * 4 else {
                report.reason = .implausibleField
                return (report, [:])
            }
            let comparable = scored.filter { $0.involves(input.index) && baseline[$0.a.session] != nil && baseline[$0.b.session] != nil }
            guard !comparable.isEmpty else { continue }
            let old = comparable.map { $0.residual(baseline[$0.a.session]!, baseline[$0.b.session]!) }
            let new = comparable.map { $0.residual(clean, clean) }
            guard percentile(new, 0.5) <= percentile(old, 0.5) + 0.35,
                  percentile(new, 0.9) <= percentile(old, 0.9) + 0.75 else {
                report.reason = .heldOutRegression
                return (report, [:])
            }
        }
        if let old = report.baselineMedianUT {
            let comparable = heldOut.compactMap { place -> Double? in
                let pairs = place.pairs.filter { baseline[$0.a.session] != nil && baseline[$0.b.session] != nil }
                return pairs.isEmpty ? nil : percentile(pairs.map { $0.residual(clean, clean) }, 0.5)
            }
            guard percentile(comparable, 0.5) <= old - max(0.25, old * 0.10) else {
                report.reason = .heldOutRegression
                return (report, [:])
            }
        } else if median > 2 {
            report.reason = .heldOutResidual
            return (report, [:])
        }
        report.reason = .accepted
        return (report, Dictionary(uniqueKeysWithValues: applied.map { ($0, clean) }))
    }

    private static func percentile(_ x: [Double], _ p: Double) -> Double {
        guard !x.isEmpty else { return .infinity }
        let sorted = x.sorted()
        let i = Double(sorted.count - 1) * p
        let lo = Int(i)
        let hi = min(lo + 1, sorted.count - 1)
        return sorted[lo] + (sorted[hi] - sorted[lo]) * (i - Double(lo))
    }

    /// Jacobi iteration for the eigenvalues of the symmetric 3x3 normal matrix.
    private static func eigenvalues(_ matrix: [[Double]]) -> [Double] {
        var m = matrix
        let indices = [(0, 1), (0, 2), (1, 2)]
        for _ in 0..<24 {
            guard let (p, q) = indices.max(by: { abs(m[$0.0][$0.1]) < abs(m[$1.0][$1.1]) }),
                  abs(m[p][q]) > 1e-10 else { break }
            let theta = atan2(2 * m[p][q], m[q][q] - m[p][p]) * 0.5
            let c = cos(theta)
            let s = sin(theta)
            let mp = m[p][p], mq = m[q][q], mpq = m[p][q]
            m[p][p] = c * c * mp - 2 * s * c * mpq + s * s * mq
            m[q][q] = s * s * mp + 2 * s * c * mpq + c * c * mq
            m[p][q] = 0
            m[q][p] = 0
            for k in 0..<3 where k != p && k != q {
                let kp = m[k][p], kq = m[k][q]
                m[k][p] = c * kp - s * kq
                m[p][k] = m[k][p]
                m[k][q] = s * kp + c * kq
                m[q][k] = m[k][q]
            }
        }
        return (0..<3).map { m[$0][$0] }.sorted()
    }
}
