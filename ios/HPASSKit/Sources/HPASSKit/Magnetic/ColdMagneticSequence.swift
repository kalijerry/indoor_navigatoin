import Foundation

/// A bounded, independent full-map check of the particle filter's first global fix.
/// The path uses only relative inertial motion, so neither map location nor yaw is assumed.
struct ColdMagneticSequence {
    struct Candidate {
        let endpoint: Point2
        let headingRad: Double
        let scale: Double
        let errorUT: Double
    }

    struct Proposal {
        let candidate: Candidate
        let position: Point2
        let offset: MagneticFeature
    }

    private struct Observation {
        let distanceCm: Double
        let position: Point2
        let feature: MagneticFeature
    }

    private static let spacingCm = 80.0
    private static let maxGapCm = 180.0
    private static let minimumSpanCm = 600.0
    private static let maxObservations = 11
    private static let headings = 24
    private static let scales = [0.9, 1.0, 1.1]
    private static let maxHypotheses = 216_000
    private static let separationCm = 300.0
    private static let agreementCm = 150.0
    private static let minimumVariationUT = 1.5
    private static let maximumErrorUT = 3.5
    private static let minimumMarginUT = 1.0

    private var observations: [Observation] = []
    private var distanceCm = 0.0
    private var position = Point2.zero
    private var searchedAtCm: Double?
    private var winner: Point2?
    private var ranked: [Candidate] = []
    var collectRanking = false
    var currentDistanceCm: Double { distanceCm }

    func hasFreshConfirmation(since distance: Double) -> Bool {
        guard let last = observations.last, last.distanceCm - distance >= 100,
              distanceCm - last.distanceCm < Self.spacingCm else { return false }
        return observations.suffix(2).count == 2 && observations[observations.count - 2].distanceCm > distance
    }

    mutating func observe(delta: Point2, feature: MagneticFeature?) {
        guard delta.x.isFinite, delta.y.isFinite else { self = Self(); return }
        distanceCm += delta.length
        position = position + delta
        if let last = observations.last, distanceCm - last.distanceCm > Self.maxGapCm {
            observations.removeAll(keepingCapacity: true)
            winner = nil
            ranked = []
        }
        if let last = observations.last, distanceCm - last.distanceCm < Self.spacingCm { return }
        guard let f = feature, f.vertical.isFinite, f.horizontal.isFinite else { return }
        observations.append(Observation(distanceCm: distanceCm, position: position, feature: f))
        if observations.count > Self.maxObservations { observations.removeFirst() }
    }

    mutating func agrees(with point: Point2, field: MagneticFieldMap, endpoints: [Point2], walkable: WalkableMap?,
                         rooms: RoomGraph?, allowUnavailable: Bool = false) -> Bool {
        guard let first = observations.first, let last = observations.last,
              last.distanceCm - first.distanceCm >= Self.minimumSpanCm,
              distanceCm - last.distanceCm < Self.spacingCm else { return allowUnavailable }
        if searchedAtCm != last.distanceCm {
            searchedAtCm = last.distanceCm
            winner = search(field: field, endpoints: endpoints, walkable: walkable, rooms: rooms)
        }
        return winner.map { $0.distance(to: point) <= Self.agreementCm } ?? allowUnavailable
    }

    mutating func diagnostics(field: MagneticFieldMap, endpoints: [Point2], walkable: WalkableMap?,
                              rooms: RoomGraph?) -> [Point2] {
        _ = agrees(with: .zero, field: field, endpoints: endpoints, walkable: walkable, rooms: rooms)
        guard let last = observations.last, searchedAtCm == last.distanceCm,
              distanceCm - last.distanceCm < Self.spacingCm else { return [] }
        return ranked.map(\.endpoint)
    }

    mutating func proposals(field: MagneticFieldMap, endpoints: [Point2], walkable: WalkableMap?,
                            rooms: RoomGraph?) -> [Proposal] {
        _ = agrees(with: .zero, field: field, endpoints: endpoints, walkable: walkable, rooms: rooms)
        guard let last = observations.last, searchedAtCm == last.distanceCm,
              distanceCm - last.distanceCm < Self.spacingCm, let best = ranked.first else { return [] }
        return ranked.prefix(while: { $0.errorUT <= min(Self.maximumErrorUT, best.errorUT + Self.minimumMarginUT) })
            .compactMap { candidate in
                let c = cos(candidate.headingRad) * candidate.scale
                let s = sin(candidate.headingRad) * candidate.scale
                func project(_ p: Point2) -> Point2 {
                    let d = p - last.position
                    return candidate.endpoint + Point2(c * d.x - s * d.y, s * d.x + c * d.y)
                }
                let current = project(position)
                guard field.sample(at: current) != nil,
                      walkable?.isSegmentClear(from: candidate.endpoint, to: current) ?? true,
                      !(rooms?.crossesWithoutDoor(from: candidate.endpoint, to: current) ?? false) else { return nil }
                var offset = MagneticFeature(total: 0, vertical: 0, horizontal: 0)
                for observation in observations {
                    guard let mapped = field.sample(at: project(observation.position))?.mean else { return nil }
                    offset = offset + (observation.feature - mapped)
                }
                return Proposal(candidate: candidate, position: current, offset: offset * (1 / Double(observations.count)))
            }
    }

    private mutating func search(field: MagneticFieldMap, endpoints: [Point2], walkable: WalkableMap?, rooms: RoomGraph?) -> Point2? {
        ranked = []
        let samplesPerEndpoint = Self.headings * Self.scales.count
        guard let last = observations.last, endpoints.count <= Self.maxHypotheses / samplesPerEndpoint else { return nil }

        let motion = observations.reversed().map { $0.position - last.position }
        let features = observations.reversed().map(\.feature)
        var variation = CenteredError()
        for f in features { variation.add(vertical: f.vertical, horizontal: f.horizontal) }
        guard variation.rms >= Self.minimumVariationUT else { return nil }

        var errors = Array(repeating: Double.infinity, count: endpoints.count)
        var headings = Array(repeating: 0.0, count: collectRanking ? endpoints.count : 0)
        var scales = headings
        for heading in 0..<Self.headings {
            let angle = 2 * Double.pi * Double(heading) / Double(Self.headings)
            for scale in Self.scales {
                let c = cos(angle) * scale, s = sin(angle) * scale
                let offsets = motion.map { Point2(c * $0.x - s * $0.y, s * $0.x + c * $0.y) }
                for i in endpoints.indices {
                    if let score = error(at: endpoints[i], offsets: offsets, features: features, field: field,
                                         walkable: walkable, rooms: rooms), score < errors[i] {
                        errors[i] = score
                        if collectRanking { headings[i] = angle; scales[i] = scale }
                    }
                }
            }
        }
        if collectRanking {
            let sorted = errors.indices.filter { errors[$0].isFinite }.sorted {
                errors[$0] == errors[$1] ? $0 < $1 : errors[$0] < errors[$1]
            }
            for i in sorted where ranked.allSatisfy({ $0.endpoint.distance(to: endpoints[i]) >= Self.separationCm }) {
                ranked.append(Candidate(endpoint: endpoints[i], headingRad: headings[i], scale: scales[i], errorUT: errors[i]))
                if ranked.count == 5 { break }
            }
        }
        guard let best = errors.indices.min(by: { errors[$0] < errors[$1] }), errors[best] <= Self.maximumErrorUT else { return nil }
        let winner = endpoints[best]
        let runnerUp = errors.indices.lazy.filter { errors[$0].isFinite && endpoints[$0].distance(to: winner) >= Self.separationCm }
            .map { errors[$0] }.min()
        guard let runnerUp, runnerUp - errors[best] >= Self.minimumMarginUT else { return nil }
        return winner
    }

    private func error(at endpoint: Point2, offsets: [Point2], features: [MagneticFeature], field: MagneticFieldMap,
                       walkable: WalkableMap?, rooms: RoomGraph?) -> Double? {
        var previous = endpoint
        var residual = CenteredError()
        for (offset, measured) in zip(offsets, features) {
            let point = endpoint + offset
            guard let mapped = field.sample(at: point)?.mean, mapped.vertical.isFinite, mapped.horizontal.isFinite,
                  walkable?.isSegmentClear(from: previous, to: point) ?? true,
                  !(rooms?.crossesWithoutDoor(from: previous, to: point) ?? false) else { return nil }
            residual.add(vertical: measured.vertical - mapped.vertical, horizontal: measured.horizontal - mapped.horizontal)
            previous = point
        }
        return residual.rms
    }

    /// Welford's update for the RMS of the two channels after fitting constant bias in each channel.
    private struct CenteredError {
        var count = 0.0
        var verticalMean = 0.0, horizontalMean = 0.0
        var sumOfSquares = 0.0

        mutating func add(vertical: Double, horizontal: Double) {
            count += 1
            let dv = vertical - verticalMean, dh = horizontal - horizontalMean
            verticalMean += dv / count
            horizontalMean += dh / count
            sumOfSquares += dv * (vertical - verticalMean) + dh * (horizontal - horizontalMean)
        }

        var rms: Double { sqrt(max(0, sumOfSquares) / (2 * count)) }
    }
}
