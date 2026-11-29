import Foundation

extension SurveySegments {
    /// Microtesla along map +x, map +y and vertical up.
    public struct MapMagneticVector {
        public let x: Double
        public let y: Double
        public let up: Double

        public init(x: Double, y: Double, up: Double) {
            self.x = x
            self.y = y
            self.up = up
        }

        func rotated(_ radians: Double) -> Self {
            let c = cos(radians), s = sin(radians)
            return Self(x: c * x - s * y, y: s * x + c * y, up: up)
        }
    }

    public struct VectorSample {
        public let p: Point2
        public let field: MapMagneticVector

        public init(p: Point2, field: MapMagneticVector) {
            self.p = p
            self.field = field
        }
    }

    public struct VectorCheck: Codable, Equatable {
        public enum Status: String, Codable { case unavailable, inconclusive, agreement, disagreement }
        public var status: Status
        public var matchedCells = 0
        public var pairCount = 0
        public var agreementPairs = 0
        public var disagreementPairs = 0
        public var overlapM = 0.0
        public var coverage = 0.0
        public var residualUT: Double?
        public var perAxisResidualUT: [Double]?
        public var contrastUT: Double?
    }

    public struct VectorConfig: Codable {
        public var cellCm = 50.0
        public var maxDistanceCm = 35.0
        public var minCells = 6
        public var probeCm = 75.0
        public var agreementUT = 3.0
        public var disagreementUT = 6.0
        public var minContrastUT = 0.5
        public init() {}
    }

    private struct VectorCell: Hashable, Comparable {
        let x: Int
        let y: Int

        init(_ x: Int, _ y: Int) { self.x = x; self.y = y }

        static func < (a: Self, b: Self) -> Bool { a.x == b.x ? a.y < b.y : a.x < b.x }
    }

    /// Cross-session diagnostics. Absolute component offsets are evidence and are retained.
    static func vectorConsistency(_ pieces: [Piece], config: VectorConfig) -> [VectorCheck?] {
        guard pieces.contains(where: { !$0.vectors.isEmpty }) else {
            return pieces.map { _ in nil }
        }
        guard config.cellCm.isFinite, config.cellCm > 0, config.maxDistanceCm.isFinite, config.maxDistanceCm > 0,
              config.maxDistanceCm <= config.cellCm, config.minCells > 0 else {
            return pieces.map { _ in VectorCheck(status: .unavailable) }
        }
        typealias Grid = [VectorCell: VectorSample]
        func cell(_ p: Point2) -> VectorCell {
            VectorCell(Int(floor(p.x / config.cellCm)), Int(floor(p.y / config.cellCm)))
        }
        func grid(_ samples: [VectorSample]) -> Grid {
            var cells: [VectorCell: (n: Double, p: Point2, x: Double, y: Double, z: Double)] = [:]
            for a in samples {
                let p = a.p, b = a.field
                guard [p.x, p.y, b.x, b.y, b.up].allSatisfy(\.isFinite),
                      abs(p.x / config.cellCm) < 1e12, abs(p.y / config.cellCm) < 1e12 else { continue }
                let key = cell(p)
                let v = cells[key] ?? (0, .zero, 0, 0, 0)
                cells[key] = (v.n + 1, v.p + p, v.x + b.x, v.y + b.y, v.z + b.up)
            }
            return cells.mapValues { v in
                VectorSample(p: v.p * (1 / v.n), field: .init(x: v.x / v.n, y: v.y / v.n, up: v.z / v.n))
            }
        }
        func nearest(_ p: Point2, in cells: Grid) -> VectorCell? {
            let key = cell(p)
            var best: VectorCell?
            var distance = config.maxDistanceCm
            for x in (key.x - 1)...(key.x + 1) {
                for y in (key.y - 1)...(key.y + 1) {
                    let k = VectorCell(x, y)
                    guard let a = cells[k] else { continue }
                    let d = p.distance(to: a.p)
                    if d <= distance && (best == nil || d < distance) {
                        best = k
                        distance = d
                    }
                }
            }
            return best
        }
        func match(_ a: Grid, _ b: Grid, shift: Point2 = .zero) -> [VectorCell: FusionVec3] {
            var errors: [VectorCell: FusionVec3] = [:]
            for (key, point) in a {
                guard let nearestKey = nearest(point.p + shift, in: b), let ref = b[nearestKey],
                      nearest(ref.p - shift, in: a) == key else { continue }
                errors[key] = FusionVec3(abs(point.field.x - ref.field.x), abs(point.field.y - ref.field.y),
                                         abs(point.field.up - ref.field.up))
            }
            return errors
        }
        func median(_ input: [Double]) -> Double? {
            let values = input.sorted()
            let i = values.count / 2
            guard !values.isEmpty else { return nil }
            return values.count % 2 == 0 ? (values[i - 1] + values[i]) / 2 : values[i]
        }
        func contrast(_ a: Grid, _ b: Grid, baseline: [VectorCell: FusionVec3]) -> Double? {
            guard config.probeCm.isFinite, config.probeCm > config.maxDistanceCm,
                  config.probeCm / config.cellCm < 1e12 else { return nil }
            var differences: [Double] = []
            for i in 0..<8 {
                let angle = Double(i) * .pi / 4
                let shifted = match(a, b, shift: Point2(config.probeCm * cos(angle), config.probeCm * sin(angle)))
                let sameCells = baseline.keys.filter { shifted[$0] != nil }
                guard sameCells.count >= config.minCells, Double(sameCells.count) >= Double(baseline.count) * 0.7,
                      let before = median(sameCells.compactMap { baseline[$0]?.norm }),
                      let after = median(sameCells.compactMap { shifted[$0]?.norm }) else { continue }
                differences.append(after - before)
            }
            return differences.count >= 2 ? median(differences) : nil
        }
        func rounded(_ value: Double) -> Double { (value * 100).rounded() / 100 }

        let references = Dictionary(grouping: pieces.filter { !$0.deleted && $0.vectorReferenceEligible }, by: \.session)
            .mapValues { grid($0.flatMap(\.vectors)) }
            .filter { !$0.value.isEmpty }
        return pieces.map { piece in
            let a = grid(piece.vectors)
            let peers = references.keys.filter { $0 != piece.session }.sorted()
            guard !piece.deleted, !a.isEmpty, !peers.isEmpty else { return VectorCheck(status: .unavailable) }
            var check = VectorCheck(status: .inconclusive)
            var matched = Set<VectorCell>()
            var residuals: [Double] = [], x: [Double] = [], y: [Double] = [], up: [Double] = [], contrasts: [Double] = []
            for peer in peers {
                guard let b = references[peer] else { continue }
                let errors = match(a, b)
                matched.formUnion(errors.keys)
                guard errors.count >= config.minCells, let score = median(errors.values.map(\.norm)),
                      let mx = median(errors.values.map(\.x)), let my = median(errors.values.map(\.y)),
                      let mz = median(errors.values.map(\.z)) else { continue }
                check.pairCount += 1
                residuals.append(score)
                x.append(mx); y.append(my); up.append(mz)
                let texture = contrast(a, b, baseline: errors)
                if let texture { contrasts.append(texture) }
                if score >= config.disagreementUT { check.disagreementPairs += 1 }
                if score <= config.agreementUT, let texture, texture >= config.minContrastUT { check.agreementPairs += 1 }
            }
            check.matchedCells = matched.count
            check.overlapM = rounded(Double(matched.count) * config.cellCm / 100)
            check.coverage = rounded(Double(matched.count) / Double(a.count))
            check.residualUT = median(residuals).map(rounded)
            if let mx = median(x), let my = median(y), let mz = median(up) {
                check.perAxisResidualUT = [mx, my, mz].map(rounded)
            }
            check.contrastUT = median(contrasts).map(rounded)
            if check.agreementPairs == 0, check.disagreementPairs > check.pairCount / 2 {
                check.status = .disagreement
            } else if check.disagreementPairs == 0, check.agreementPairs > check.pairCount / 2 {
                check.status = .agreement
            }
            return check
        }
    }
}
