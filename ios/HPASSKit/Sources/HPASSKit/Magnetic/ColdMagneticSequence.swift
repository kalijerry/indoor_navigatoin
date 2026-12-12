import Foundation
import Dispatch

public struct SequenceRetrievalAudit: Encodable {
    public struct Sample: Codable {
        public let position: Point2
        public let distanceCm: Double
        public let vertical: Double
        public let horizontal: Double
        public let motionMs: Int64
        public let magneticMs: Int64
    }

    public struct Arm: Encodable {
        public let status: String
        public let method: String
        public let poses: Int
        public let elapsedMs: Double?
        public let endpoints: [Point2]
        public let errorsUT: [Double?]
        public let topFive: [Point2]
    }

    public let distanceCm: Double
    public let observations: Int
    public let samples: [Sample]
    public let mappedEndpoints: [Point2]
    public let bounded: Arm
    public let exhaustive: Arm
}

/// A bounded, independent full-map check of the particle filter's first global fix.
/// The path uses only relative inertial motion, so neither map location nor yaw is assumed.
struct ColdMagneticSequence {
    enum RetrievalStatus: String {
        case waiting, ranked
        case budgetBlocked = "budget_blocked"
        case noMatch = "no_match"
    }

    enum RetrievalMethod: String {
        case none, exhaustive
        case coarseToFine = "coarse_to_fine"
    }

    struct Candidate {
        let endpoint: Point2
        let headingRad: Double
        let scale: Double
        let errorUT: Double

        /// The endpoint belongs to the last sampled observation, in the map frame.
        func project(_ displacement: Point2) -> Point2 {
            let c = cos(headingRad) * scale, s = sin(headingRad) * scale
            return endpoint + Point2(c * displacement.x - s * displacement.y,
                                     s * displacement.x + c * displacement.y)
        }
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
        var timing: (motionMs: Int64, magneticMs: Int64)?
    }

    private static let spacingCm = 80.0
    private static let maxGapCm = 180.0
    private static let minimumSpanCm = 600.0
    private static let maxObservations = 11
    private static let headings = 24
    private static let scales = [0.9, 1.0, 1.1]
    private static let maxHypotheses = 216_000
    private static let coarseHeadings = 12
    private static let coarseEndpointLimit = 6_000
    private static let separationCm = 300.0
    private static let agreementCm = 150.0
    private static let minimumVariationUT = 1.5
    private static let maximumErrorUT = 3.5
    private static let minimumMarginUT = 1.0

    private var observations: [Observation] = []
    private var distanceCm = 0.0
    private var position = Point2.zero
    private var searchedAtCm: Double?
    private var winner: Candidate?
    private var ranked: [Candidate] = []
    private var completedStatus = RetrievalStatus.waiting
    private var completedMethod = RetrievalMethod.none
    private(set) var searchedPoses = 0
    private(set) var searchIndex = 0
    private(set) var searchElapsedMs: Double?
    private var captureAuditScores = false
    private var auditScores: [Candidate] = []
    var collectRanking = false
    var allowCoarseToFine = false
    // Tests may compare against a larger offline exhaustive oracle.
    var exhaustiveEndpointLimit = ColdMagneticSequence.maxHypotheses
        / (ColdMagneticSequence.headings * ColdMagneticSequence.scales.count)
    var currentDistanceCm: Double { distanceCm }

    mutating func stampObservation(motionMs: Int64, magneticMs: Int64) {
        guard let index = observations.indices.last, observations[index].distanceCm == distanceCm,
              observations[index].timing == nil else { return }
        observations[index].timing = (motionMs, magneticMs)
    }

    private var readyDistanceCm: Double? {
        guard let first = observations.first, let last = observations.last,
              last.distanceCm - first.distanceCm >= Self.minimumSpanCm,
              distanceCm - last.distanceCm < Self.spacingCm else { return nil }
        return last.distanceCm
    }

    var retrievalStatus: RetrievalStatus { readyDistanceCm == searchedAtCm ? completedStatus : .waiting }
    var retrievalMethod: RetrievalMethod { readyDistanceCm == searchedAtCm ? completedMethod : .none }

    /// Compare the same sampled prefix on diagnostic copies. The callback scores the
    /// final sampled observation at its own replay timestamp.
    func audit(field: MagneticFieldMap, endpoints: [Point2], walkable: WalkableMap?,
               rooms: RoomGraph?) -> SequenceRetrievalAudit? {
        guard let readyDistanceCm, readyDistanceCm == distanceCm else { return nil }
        func evaluate(exhaustive: Bool) -> SequenceRetrievalAudit.Arm {
            var snapshot = self
            snapshot.searchedAtCm = nil
            snapshot.collectRanking = true
            snapshot.captureAuditScores = true
            snapshot.allowCoarseToFine = true
            if exhaustive { snapshot.exhaustiveEndpointLimit = endpoints.count }
            _ = snapshot.agrees(with: .zero, field: field, endpoints: endpoints, walkable: walkable, rooms: rooms)
            return .init(status: snapshot.retrievalStatus.rawValue, method: snapshot.retrievalMethod.rawValue,
                         poses: snapshot.searchedPoses, elapsedMs: snapshot.searchElapsedMs,
                         endpoints: snapshot.auditScores.map(\.endpoint),
                         errorsUT: snapshot.auditScores.map { $0.errorUT.isFinite ? $0.errorUT : nil },
                         topFive: snapshot.ranked.map(\.endpoint))
        }
        let samples = observations.compactMap { observation -> SequenceRetrievalAudit.Sample? in
            guard let timing = observation.timing else { return nil }
            return .init(position: observation.position, distanceCm: observation.distanceCm, vertical: observation.feature.vertical,
                         horizontal: observation.feature.horizontal, motionMs: timing.motionMs, magneticMs: timing.magneticMs)
        }
        return SequenceRetrievalAudit(distanceCm: readyDistanceCm, observations: observations.count, samples: samples,
                                      mappedEndpoints: endpoints,
                                      bounded: evaluate(exhaustive: false), exhaustive: evaluate(exhaustive: true))
    }

    mutating func reset() {
        let previousIndex = searchIndex
        self = Self()
        searchIndex = previousIndex
    }

    func hasFreshConfirmation(since distance: Double) -> Bool {
        guard let last = observations.last, last.distanceCm - distance >= 100,
              distanceCm - last.distanceCm < Self.spacingCm else { return false }
        return observations.suffix(2).count == 2 && observations[observations.count - 2].distanceCm > distance
    }

    mutating func observe(delta: Point2, feature: MagneticFeature?) {
        guard delta.x.isFinite, delta.y.isFinite else { reset(); return }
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

    private mutating func prepareSearch(field: MagneticFieldMap, endpoints: [Point2], walkable: WalkableMap?,
                                         rooms: RoomGraph?) -> Observation? {
        guard let readyDistanceCm else { return nil }
        if searchedAtCm != readyDistanceCm {
            searchedAtCm = readyDistanceCm
            let started = DispatchTime.now().uptimeNanoseconds
            winner = search(field: field, endpoints: endpoints, walkable: walkable, rooms: rooms)
            searchElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            searchIndex += 1
        }
        return observations.last
    }

    /// Reuse the scored prefix, never its old coordinates. Recheck the unsampled tail
    /// at every query without changing the original ranking or promoting a runner-up.
    private func currentPosition(of candidate: Candidate, from last: Observation, field: MagneticFieldMap,
                                 walkable: WalkableMap?, rooms: RoomGraph?) -> Point2? {
        let current = candidate.project(position - last.position)
        guard let mapped = field.sample(at: current)?.mean, mapped.vertical.isFinite, mapped.horizontal.isFinite,
              walkable?.isRouteSegmentClear(from: candidate.endpoint, to: current) ?? true,
              !(rooms?.routeCrossesWithoutDoor(from: candidate.endpoint, to: current) ?? false) else { return nil }
        return current
    }

    mutating func agrees(with point: Point2, field: MagneticFieldMap, endpoints: [Point2], walkable: WalkableMap?,
                         rooms: RoomGraph?, allowUnavailable: Bool = false) -> Bool {
        guard let last = prepareSearch(field: field, endpoints: endpoints, walkable: walkable, rooms: rooms),
              let winner, let current = currentPosition(of: winner, from: last, field: field,
                                                       walkable: walkable, rooms: rooms) else { return allowUnavailable }
        return current.distance(to: point) <= Self.agreementCm
    }

    mutating func diagnostics(field: MagneticFieldMap, endpoints: [Point2], walkable: WalkableMap?,
                              rooms: RoomGraph?) -> [Point2] {
        guard let last = prepareSearch(field: field, endpoints: endpoints, walkable: walkable, rooms: rooms) else { return [] }
        return ranked.compactMap { currentPosition(of: $0, from: last, field: field, walkable: walkable, rooms: rooms) }
    }

    mutating func proposals(field: MagneticFieldMap, endpoints: [Point2], walkable: WalkableMap?,
                            rooms: RoomGraph?) -> [Proposal] {
        guard let last = prepareSearch(field: field, endpoints: endpoints, walkable: walkable, rooms: rooms),
              let best = ranked.first else { return [] }
        return ranked.prefix(while: { $0.errorUT <= min(Self.maximumErrorUT, best.errorUT + Self.minimumMarginUT) })
            .compactMap { candidate in
                guard let current = currentPosition(of: candidate, from: last, field: field,
                                                    walkable: walkable, rooms: rooms) else { return nil }
                var offset = MagneticFeature(total: 0, vertical: 0, horizontal: 0)
                for observation in observations {
                    let sampled = candidate.project(observation.position - last.position)
                    guard let mapped = field.sample(at: sampled)?.mean else { return nil }
                    offset = offset + (observation.feature - mapped)
                }
                return Proposal(candidate: candidate, position: current, offset: offset * (1 / Double(observations.count)))
            }
    }

    private mutating func search(field: MagneticFieldMap, endpoints: [Point2], walkable: WalkableMap?, rooms: RoomGraph?,
                                 ignoreVariationGate: Bool = false) -> Candidate? {
        ranked = []
        if captureAuditScores { auditScores = [] }
        searchedPoses = 0
        completedMethod = .none
        let needsCoarseSearch = endpoints.count > exhaustiveEndpointLimit
        guard !needsCoarseSearch || allowCoarseToFine else {
            completedStatus = .budgetBlocked
            return nil
        }
        completedStatus = .noMatch
        guard let last = observations.last else { return nil }

        let motion = observations.reversed().map { $0.position - last.position }
        let features = observations.reversed().map(\.feature)
        guard ignoreVariationGate || Self.variation(features) >= Self.minimumVariationUT else { return nil }

        let exactEndpoints: [Point2]
        if needsCoarseSearch {
            completedMethod = .coarseToFine
            let tiles = Self.coarseTiles(endpoints, initialSizeCm: field.cellCm)
            let representatives = tiles.indices.map { endpoints[$0] }
            searchedPoses = representatives.count * Self.coarseHeadings
            let coarse = score(endpoints: representatives, motion: motion, features: features,
                               headingCount: Self.coarseHeadings, scales: [1],
                               field: field, walkable: walkable, rooms: rooms)
            let refineLimit = (Self.maxHypotheses - searchedPoses) / (Self.headings * Self.scales.count)
            exactEndpoints = Self.refinementEndpoints(endpoints, coarse: coarse, tileSizeCm: tiles.sizeCm,
                                                      limit: refineLimit)
        } else {
            completedMethod = .exhaustive
            exactEndpoints = endpoints
        }
        searchedPoses += exactEndpoints.count * Self.headings * Self.scales.count
        let scores = score(endpoints: exactEndpoints, motion: motion, features: features,
                           headingCount: Self.headings, scales: Self.scales,
                           field: field, walkable: walkable, rooms: rooms)
        if captureAuditScores { auditScores = scores }
        if collectRanking {
            ranked = Self.separatedRanking(scores)
        }
        guard let best = scores.indices.min(by: { scores[$0].errorUT < scores[$1].errorUT }),
              scores[best].errorUT <= Self.maximumErrorUT else { return nil }
        completedStatus = .ranked
        // A shortlist cannot establish that the best mode is globally unique.
        guard !needsCoarseSearch else { return nil }
        let winner = scores[best].endpoint
        let runnerUp = scores.lazy.filter { $0.errorUT.isFinite && $0.endpoint.distance(to: winner) >= Self.separationCm }
            .map(\.errorUT).min()
        guard let runnerUp, runnerUp - scores[best].errorUT >= Self.minimumMarginUT else { return nil }
        return scores[best]
    }

    private func score(endpoints: [Point2], motion: [Point2], features: [MagneticFeature],
                       headingCount: Int, scales: [Double], field: MagneticFieldMap,
                       walkable: WalkableMap?, rooms: RoomGraph?) -> [Candidate] {
        var scores = endpoints.map { Candidate(endpoint: $0, headingRad: 0, scale: 1, errorUT: .infinity) }
        for heading in 0..<headingCount {
            let angle = 2 * Double.pi * Double(heading) / Double(headingCount)
            for scale in scales {
                let offsets = Self.poseOffsets(motion, angle: angle, scale: scale)
                for i in endpoints.indices {
                    if let score = error(at: endpoints[i], offsets: offsets, features: features, field: field,
                                         walkable: walkable, rooms: rooms), score < scores[i].errorUT {
                        scores[i] = Candidate(endpoint: endpoints[i], headingRad: angle, scale: scale, errorUT: score)
                    }
                }
            }
        }
        return scores
    }

    private static func poseOffsets(_ motion: [Point2], angle: Double, scale: Double) -> [Point2] {
        let c = cos(angle) * scale, s = sin(angle) * scale
        return motion.map { Point2(c * $0.x - s * $0.y, s * $0.x + c * $0.y) }
    }

    private static func rankedIndices(_ scores: [Candidate]) -> [Int] {
        scores.indices.filter { scores[$0].errorUT.isFinite }.sorted {
            scores[$0].errorUT == scores[$1].errorUT ? $0 < $1 : scores[$0].errorUT < scores[$1].errorUT
        }
    }

    private static func separatedRanking(_ scores: [Candidate]) -> [Candidate] {
        var ranked: [Candidate] = []
        for i in rankedIndices(scores) where ranked.allSatisfy({ $0.endpoint.distance(to: scores[i].endpoint) >= separationCm }) {
            ranked.append(scores[i])
            if ranked.count == 5 { break }
        }
        return ranked
    }

    private struct Tile: Hashable {
        let x: Int
        let y: Int
    }

    private static func coarseTiles(_ endpoints: [Point2], initialSizeCm: Double) -> (indices: [Int], sizeCm: Double) {
        var size = initialSizeCm
        while true {
            var tiles: [Tile: (index: Int, distance: Double)] = [:]
            for (index, point) in endpoints.enumerated() {
                let tile = Tile(x: Int(floor(point.x / size)), y: Int(floor(point.y / size)))
                let center = Point2((Double(tile.x) + 0.5) * size, (Double(tile.y) + 0.5) * size)
                let distance = point.distance(to: center)
                if distance < (tiles[tile]?.distance ?? .infinity) { tiles[tile] = (index, distance) }
            }
            if tiles.count <= Self.coarseEndpointLimit {
                return (tiles.values.map(\.index).sorted(), size)
            }
            size *= 2
        }
    }

    private static func refinementEndpoints(_ endpoints: [Point2], coarse: [Candidate], tileSizeCm: Double,
                                            limit: Int) -> [Point2] {
        let radius = max(separationCm, tileSizeCm * 2)
        var seeds: [Point2] = []
        for index in rankedIndices(coarse) where seeds.allSatisfy({ $0.distance(to: coarse[index].endpoint) >= radius }) {
            seeds.append(coarse[index].endpoint)
            if seeds.count == 24 { break }
        }
        guard !seeds.isEmpty else { return [] }
        var neighborhoods = Array(repeating: [(index: Int, distance: Double)](), count: seeds.count)
        for (index, endpoint) in endpoints.enumerated() {
            var nearest: Int?
            var distance = radius
            for seed in seeds.indices {
                let candidate = endpoint.distance(to: seeds[seed])
                if candidate < distance {
                    nearest = seed
                    distance = candidate
                }
            }
            if let nearest { neighborhoods[nearest].append((index, distance)) }
        }
        for i in neighborhoods.indices {
            neighborhoods[i].sort { $0.distance == $1.distance ? $0.index < $1.index : $0.distance < $1.distance }
        }
        var shortlisted: [Int] = []
        // Give every retained basin refinement slots even when one basin contains a dense room.
        for depth in 0..<(neighborhoods.map(\.count).max() ?? 0) {
            for neighborhood in neighborhoods where depth < neighborhood.count {
                shortlisted.append(neighborhood[depth].index)
                if shortlisted.count == limit { return shortlisted.sorted().map { endpoints[$0] } }
            }
        }
        return shortlisted.sorted().map { endpoints[$0] }
    }

    private func error(at endpoint: Point2, offsets: [Point2], features: [MagneticFeature], field: MagneticFieldMap,
                       walkable: WalkableMap?, rooms: RoomGraph?) -> Double? {
        residual(at: endpoint, offsets: offsets, features: features, field: field, walkable: walkable, rooms: rooms)?.rms
    }

    private func residual(at endpoint: Point2, offsets: [Point2], features: [MagneticFeature], field: MagneticFieldMap,
                          walkable: WalkableMap?, rooms: RoomGraph?) -> CenteredError? {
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
        return residual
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

        var meanSquared: Double { max(0, sumOfSquares) / (2 * count) }
        var rms: Double { sqrt(meanSquared) }
    }

    private static func variation(_ features: [MagneticFeature]) -> Double {
        var variation = CenteredError()
        for feature in features { variation.add(vertical: feature.vertical, horizontal: feature.horizontal) }
        return variation.rms
    }
}

public struct SequenceGeometryAudit {
    public struct Window: Decodable {
        let id: String
        let samples: [SequenceRetrievalAudit.Sample]
        let reference: [Point2]
        let referenceInPDRFrame: [Point2]
        let alignedPDR: [Point2]
    }

    public struct Request: Decodable {
        let windows: [Window]
    }

    public struct PathScore: Encodable {
        public let supportedSamples: Int
        public let walkableSamples: Int
        public let blockedSegments: Int
        public let doorlessRoomCrossings: Int
        public let centeredErrorUT: Double?
        public let feasible: Bool
    }

    public struct Result: Encodable {
        public let id: String
        public let variationUT: Double
        public let passesVariationGate: Bool
        public let pdr: SequenceRetrievalAudit.Arm
        public let referenceShape: SequenceRetrievalAudit.Arm
        public let referenceShapeMapFrame: SequenceRetrievalAudit.Arm
        public let translatedReference: SequenceRetrievalAudit.Arm
        public let nativeReference: PathScore
        public let alignedPDR: PathScore
    }

    public enum InputError: Error { case invalidWindow(String) }

    public static func fieldObject(_ field: MagneticFieldMap) -> [String: Any] {
        func features(_ values: [MagneticFeature?]) -> [Any] {
            values.map { value -> Any in
                guard let value else { return NSNull() }
                return [value.total, value.vertical, value.horizontal]
            }
        }
        return ["cellCm": field.cellCm, "cols": field.cols, "rows": field.rows,
                "cells": features(field.cells), "sigma": features(field.sigmas)]
    }

    public static func evaluate(_ request: Request, field: MagneticFieldMap,
                                walkable: WalkableMap?, rooms: RoomGraph?) throws -> [Result] {
        let endpoints = MagneticLocalizer.mappedCells(field: field, walkable: walkable)
        return try request.windows.map { window in
            guard let truth = window.reference.last, (2...11).contains(window.samples.count),
                  window.reference.count == window.samples.count, window.alignedPDR.count == window.samples.count,
                  window.referenceInPDRFrame.count == window.samples.count,
                  window.samples.allSatisfy({ $0.distanceCm.isFinite && $0.vertical.isFinite && $0.horizontal.isFinite }),
                  (window.reference + window.referenceInPDRFrame + window.alignedPDR + window.samples.map(\.position)).allSatisfy({
                      $0.x.isFinite && $0.y.isFinite
                  }) else { throw InputError.invalidWindow(window.id) }
            let nearby = endpoints.filter { $0.distance(to: truth) <= 300 }
            return ColdMagneticSequence.compareGeometry(window, field: field, endpoints: endpoints, nearby: nearby,
                                                       walkable: walkable, rooms: rooms)
        }
    }
}

public struct SequenceOffsetAudit {
    public struct Window: Decodable {
        let id: String
        let samples: [SequenceRetrievalAudit.Sample]
    }

    public struct Request: Decodable {
        let tauVerticalUT: Double
        let tauHorizontalUT: Double
        let windows: [Window]
    }

    public struct Result: Encodable {
        public let id: String
        public let variationUT: Double
        public let passesVariationGate: Bool
        public let feasiblePoses: Int
        public let centered: SequenceRetrievalAudit.Arm
        public let shrinkage: SequenceRetrievalAudit.Arm
    }

    public enum InputError: Error { case invalidPrior, invalidWindow(String) }

    public static func evaluate(_ request: Request, field: MagneticFieldMap,
                                walkable: WalkableMap?) throws -> [Result] {
        guard [request.tauVerticalUT, request.tauHorizontalUT].allSatisfy({ $0.isFinite && $0 >= 1 }) else {
            throw InputError.invalidPrior
        }
        let endpoints = MagneticLocalizer.mappedCells(field: field, walkable: walkable)
        return try request.windows.map { window in
            guard (2...11).contains(window.samples.count),
                  window.samples.allSatisfy({ $0.position.x.isFinite && $0.position.y.isFinite
                      && $0.vertical.isFinite && $0.horizontal.isFinite }) else {
                throw InputError.invalidWindow(window.id)
            }
            return ColdMagneticSequence().compareOffset(window, request: request,
                                                         field: field, endpoints: endpoints, walkable: walkable)
        }
    }
}

extension ColdMagneticSequence {
    fileprivate func compareOffset(_ window: SequenceOffsetAudit.Window, request: SequenceOffsetAudit.Request,
                                    field: MagneticFieldMap, endpoints: [Point2], walkable: WalkableMap?)
        -> SequenceOffsetAudit.Result {
        let observations = window.samples.reversed()
        let features = observations.map { MagneticFeature(total: 0, vertical: $0.vertical, horizontal: $0.horizontal) }
        let variationUT = Self.variation(features)
        guard let last = observations.first, variationUT >= Self.minimumVariationUT else {
            let ignored = SequenceRetrievalAudit.Arm(status: "no_match", method: "none", poses: 0, elapsedMs: nil,
                                                      endpoints: [], errorsUT: [], topFive: [])
            return .init(id: window.id, variationUT: variationUT, passesVariationGate: false, feasiblePoses: 0,
                         centered: ignored, shrinkage: ignored)
        }
        let motion = observations.map { $0.position - last.position }
        let sigma = Self.maximumErrorUT
        // The prefix supplies one effective offset observation because it is correlated.
        let verticalWeight = 1 / (2 * (1 + pow(request.tauVerticalUT / sigma, 2)))
        let horizontalWeight = 1 / (2 * (1 + pow(request.tauHorizontalUT / sigma, 2)))
        var centered = endpoints.map { Candidate(endpoint: $0, headingRad: 0, scale: 1, errorUT: .infinity) }
        var shrinkage = centered
        var feasible = 0
        for heading in 0..<Self.headings {
            let angle = 2 * Double.pi * Double(heading) / Double(Self.headings)
            for scale in Self.scales {
                let offsets = Self.poseOffsets(motion, angle: angle, scale: scale)
                for i in endpoints.indices {
                    let p = endpoints[i]
                    guard let r = residual(at: p, offsets: offsets, features: features, field: field,
                                           walkable: walkable, rooms: nil) else { continue }
                    feasible += 1
                    let centeredError = r.rms
                    let shrinkageError = sqrt(r.meanSquared + verticalWeight * r.verticalMean * r.verticalMean
                                              + horizontalWeight * r.horizontalMean * r.horizontalMean)
                    if centeredError < centered[i].errorUT {
                        centered[i] = Candidate(endpoint: p, headingRad: angle, scale: scale, errorUT: centeredError)
                    }
                    if shrinkageError < shrinkage[i].errorUT {
                        shrinkage[i] = Candidate(endpoint: p, headingRad: angle, scale: scale, errorUT: shrinkageError)
                    }
                }
            }
        }
        func arm(_ scores: [Candidate]) -> SequenceRetrievalAudit.Arm {
            let ranking = Self.separatedRanking(scores)
            return .init(status: ranking.first.map { $0.errorUT <= Self.maximumErrorUT } == true ? "ranked" : "no_match",
                         method: "exhaustive", poses: endpoints.count * Self.headings * Self.scales.count,
                         elapsedMs: nil, endpoints: endpoints, errorsUT: scores.map { $0.errorUT.isFinite ? $0.errorUT : nil },
                         topFive: ranking.map(\.endpoint))
        }
        return .init(id: window.id, variationUT: variationUT, passesVariationGate: true, feasiblePoses: feasible,
                     centered: arm(centered), shrinkage: arm(shrinkage))
    }
}

extension ColdMagneticSequence {
    fileprivate static func compareGeometry(_ window: SequenceGeometryAudit.Window, field: MagneticFieldMap,
                                            endpoints: [Point2], nearby: [Point2], walkable: WalkableMap?,
                                            rooms: RoomGraph?) -> SequenceGeometryAudit.Result {
        let pdr = window.samples.map(\.position)
        let features = window.samples.map { MagneticFeature(total: 0, vertical: $0.vertical, horizontal: $0.horizontal) }
        let variationUT = variation(Array(features.reversed()))
        func exact(_ positions: [Point2]) -> SequenceRetrievalAudit.Arm {
            var snapshot = Self()
            snapshot.collectRanking = true
            snapshot.captureAuditScores = true
            snapshot.exhaustiveEndpointLimit = endpoints.count
            snapshot.observations = positions.indices.map { i in
                Observation(distanceCm: window.samples[i].distanceCm, position: positions[i], feature: features[i])
            }
            let started = DispatchTime.now().uptimeNanoseconds
            _ = snapshot.search(field: field, endpoints: endpoints, walkable: walkable, rooms: rooms,
                                ignoreVariationGate: true)
            return .init(status: snapshot.completedStatus.rawValue, method: snapshot.completedMethod.rawValue,
                         poses: snapshot.searchedPoses, elapsedMs: Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000,
                         endpoints: snapshot.auditScores.map(\.endpoint),
                         errorsUT: snapshot.auditScores.map { $0.errorUT.isFinite ? $0.errorUT : nil },
                         topFive: snapshot.ranked.map(\.endpoint))
        }
        func path(_ points: [Point2]) -> SequenceGeometryAudit.PathScore {
            var residual = CenteredError()
            var supported = 0
            for (position, feature) in zip(points, features).reversed() {
                guard let mapped = field.sample(at: position)?.mean,
                      mapped.vertical.isFinite, mapped.horizontal.isFinite else { continue }
                residual.add(vertical: feature.vertical - mapped.vertical, horizontal: feature.horizontal - mapped.horizontal)
                supported += 1
            }
            let walkableSamples = points.filter { walkable?.isWalkable($0) ?? true }.count
            let segments = zip(points, points.dropFirst())
            let blocked = segments.filter { !(walkable?.isSegmentClear(from: $0.0, to: $0.1) ?? true) }.count
            let crossings = segments.filter { rooms?.crossesWithoutDoor(from: $0.0, to: $0.1) ?? false }.count
            return .init(supportedSamples: supported, walkableSamples: walkableSamples, blockedSegments: blocked,
                         doorlessRoomCrossings: crossings, centeredErrorUT: supported == points.count ? residual.rms : nil,
                         feasible: supported == points.count && walkableSamples == points.count && blocked == 0 && crossings == 0)
        }
        // The native translated control uses map-frame orientation and unit scale, on the same nearby grid.
        let offsets = window.reference.reversed().map { $0 - window.reference[window.reference.count - 1] }
        let started = DispatchTime.now().uptimeNanoseconds
        let translated = Self().score(endpoints: nearby, motion: offsets, features: Array(features.reversed()),
                                      headingCount: 1, scales: [1], field: field, walkable: walkable, rooms: rooms)
        let translatedArm = SequenceRetrievalAudit.Arm(status: "diagnostic", method: "native_translated", poses: nearby.count,
            elapsedMs: Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000, endpoints: nearby,
            errorsUT: translated.map { $0.errorUT.isFinite ? $0.errorUT : nil }, topFive: [])
        return .init(id: window.id, variationUT: variationUT, passesVariationGate: variationUT >= minimumVariationUT,
                     pdr: exact(pdr), referenceShape: exact(window.referenceInPDRFrame),
                     referenceShapeMapFrame: exact(window.reference), translatedReference: translatedArm,
                     nativeReference: path(window.reference), alignedPDR: path(window.alignedPDR))
    }
}

/// Offline evaluation of frozen sequence poses against later magnetic observations.
public enum SequencePersistenceAudit {
    public struct Request: Decodable {
        let prefix: [SequenceRetrievalAudit.Sample]
        let continuation: [SequenceRetrievalAudit.Sample]
    }

    public struct Check: Encodable {
        public let position: Point2
        public let futureRMS: Double
    }

    public struct Candidate: Encodable {
        public let endpoint: Point2
        public let headingRad: Double
        public let scale: Double
        public let prefixErrorUT: Double
        public let checks: [Check?]
    }

    public struct Result: Encodable {
        public let prefixStatus: String
        public let checkpoints: [Int]
        public let candidates: [Candidate]
        public let winners: [Int?]
        public let marginsUT: [Double?]
        public let stableWinner: Int?
    }

    public enum InputError: Error { case invalidObservations }

    public static func evaluate(_ request: Request, field: MagneticFieldMap, walkable: WalkableMap?,
                                rooms: RoomGraph?) throws -> Result {
        let samples = request.prefix + request.continuation
        guard (2...11).contains(request.prefix.count), request.continuation.count <= 6,
              samples.allSatisfy({
                  $0.position.x.isFinite && $0.position.y.isFinite && $0.distanceCm.isFinite
                      && $0.vertical.isFinite && $0.horizontal.isFinite && $0.magneticMs >= 0
                      && $0.magneticMs <= $0.motionMs && $0.motionMs - $0.magneticMs <= 250
              }), zip(samples, samples.dropFirst()).allSatisfy({
                  $0.distanceCm < $1.distanceCm && $0.motionMs < $1.motionMs && $0.magneticMs < $1.magneticMs
              }) else { throw InputError.invalidObservations }
        return ColdMagneticSequence.persistence(prefix: request.prefix, continuation: request.continuation, field: field,
                                                walkable: walkable, rooms: rooms)
    }
}

extension ColdMagneticSequence {
    fileprivate static func persistence(prefix: [SequenceRetrievalAudit.Sample],
                                        continuation: [SequenceRetrievalAudit.Sample], field: MagneticFieldMap,
                                        walkable: WalkableMap?, rooms: RoomGraph?) -> SequencePersistenceAudit.Result {
        let last = prefix[prefix.count - 1]
        let future = continuation.prefix { $0.distanceCm - last.distanceCm <= 400 }
        var checkpoints: [Int] = []
        if let first = future.firstIndex(where: {
            $0.distanceCm - last.distanceCm >= 100 && $0.motionMs - last.motionMs >= 1_000
        }) {
            checkpoints.append(first)
            if let next = future.dropFirst(first + 1).firstIndex(where: {
                $0.distanceCm - future[first].distanceCm >= 100
            }) {
                checkpoints.append(next)
            }
        }

        let endpoints = MagneticLocalizer.mappedCells(field: field, walkable: walkable)
        let features = prefix.reversed().map { MagneticFeature(total: 0, vertical: $0.vertical, horizontal: $0.horizontal) }
        let motion = prefix.reversed().map { $0.position - last.position }
        let signalPresent = variation(features) >= minimumVariationUT
        let ranking = signalPresent ? separatedRanking(Self().score(endpoints: endpoints, motion: motion, features: features,
                                                                     headingCount: headings, scales: scales, field: field,
                                                                     walkable: walkable, rooms: rooms)) : []
        let status = !signalPresent ? "variation_blocked"
            : (ranking.first.map { $0.errorUT <= maximumErrorUT } == true ? "ranked" : "no_match")
        let candidates = ranking.map { candidate -> SequencePersistenceAudit.Candidate in
            let offsets = poseOffsets(motion, angle: candidate.headingRad, scale: candidate.scale)
            let bias = Self().residual(at: candidate.endpoint, offsets: offsets, features: features,
                                       field: field, walkable: walkable, rooms: rooms)
            var checks = [SequencePersistenceAudit.Check?](repeating: nil, count: checkpoints.count)
            if let bias, let lastCheck = checkpoints.last {
                let futureOffsets = poseOffsets(future.map { $0.position - last.position },
                                                angle: candidate.headingRad, scale: candidate.scale)
                var previous = candidate.endpoint
                var sumSquared = 0.0
                var scored = 0
                for i in 0...lastCheck {
                    let point = candidate.endpoint + futureOffsets[i]
                    guard let mapped = field.sample(at: point)?.mean, mapped.vertical.isFinite, mapped.horizontal.isFinite,
                          walkable?.isSegmentClear(from: previous, to: point) ?? true,
                          !(rooms?.crossesWithoutDoor(from: previous, to: point) ?? false) else { break }
                    previous = point
                    guard let check = checkpoints.firstIndex(of: i) else { continue }
                    let vertical = future[i].vertical - mapped.vertical - bias.verticalMean
                    let horizontal = future[i].horizontal - mapped.horizontal - bias.horizontalMean
                    sumSquared += vertical * vertical + horizontal * horizontal
                    scored += 1
                    checks[check] = .init(position: point, futureRMS: sqrt(sumSquared / (2 * Double(scored))))
                }
            }
            return .init(endpoint: candidate.endpoint, headingRad: candidate.headingRad, scale: candidate.scale,
                         prefixErrorUT: candidate.errorUT, checks: checks)
        }
        var winners: [Int?] = []
        var margins: [Double?] = []
        for checkpoint in checkpoints.indices {
            let scored: [(rank: Int, error: Double)] = candidates.indices.compactMap { rank in
                guard let check = candidates[rank].checks[checkpoint] else { return nil }
                return (rank, check.futureRMS)
            }
            let sorted = scored.sorted { a, b in
                a.error == b.error ? a.rank < b.rank : a.error < b.error
            }
            winners.append(sorted.first?.rank)
            margins.append(sorted.count >= 2 ? sorted[1].error - sorted[0].error : nil)
        }
        let stable = winners.count == 2 && winners[0] == winners[1]
            && margins.allSatisfy { ($0 ?? -.infinity) >= minimumMarginUT } ? winners[0] : nil
        return .init(prefixStatus: status, checkpoints: checkpoints, candidates: candidates,
                     winners: winners, marginsUT: margins, stableWinner: stable)
    }
}
