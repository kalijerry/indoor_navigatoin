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

    private struct VectorCell: Hashable {
        let x: Int
        let y: Int

        init(_ x: Int, _ y: Int) { self.x = x; self.y = y }

    }

    private struct VectorBounds {
        var minX: Double
        var minY: Double
        var maxX: Double
        var maxY: Double

        func overlaps(_ b: Self, shift: Point2 = .zero, tolerance: Double) -> Bool {
            minX + shift.x <= b.maxX + tolerance && maxX + shift.x >= b.minX - tolerance &&
                minY + shift.y <= b.maxY + tolerance && maxY + shift.y >= b.minY - tolerance
        }
    }

    /// Cross-session diagnostics. Absolute component offsets are evidence and are retained.
    static func vectorConsistency(_ pieces: [Piece], config: VectorConfig) -> [VectorCheck?] {
        guard pieces.contains(where: { !$0.vectors.isEmpty }) else {
            return pieces.map { _ in nil }
        }
        guard config.cellCm.isFinite, config.cellCm > 0, config.maxDistanceCm.isFinite, config.maxDistanceCm > 0,
              config.maxDistanceCm <= config.cellCm, config.minCells > 0, config.probeCm.isFinite,
              config.agreementUT.isFinite, config.disagreementUT.isFinite, config.minContrastUT.isFinite else {
            return pieces.map { _ in VectorCheck(status: .unavailable) }
        }
        typealias Grid = [VectorCell: VectorSample]
        func cell(_ p: Point2) -> VectorCell {
            VectorCell(Int(floor(p.x / config.cellCm + 1e-9)), Int(floor(p.y / config.cellCm + 1e-9)))
        }
        func grid(_ samples: [VectorSample]) -> Grid {
            var cells: [VectorCell: (n: Double, p: Point2, x: Double, y: Double, z: Double)] = [:]
            for a in samples {
                let p = a.p, b = a.field
                guard [p.x, p.y, b.x, b.y, b.up].allSatisfy(\.isFinite), abs(b.x) <= 150, abs(b.y) <= 150, abs(b.up) <= 150,
                      abs(p.x / config.cellCm) < 1e12, abs(p.y / config.cellCm) < 1e12 else { continue }
                let key = cell(p)
                let v = cells[key] ?? (0, .zero, 0, 0, 0)
                cells[key] = (v.n + 1, v.p + p, v.x + b.x, v.y + b.y, v.z + b.up)
            }
            return cells.mapValues { v in
                let w = 1 / v.n
                return VectorSample(p: v.p * w, field: .init(x: v.x * w, y: v.y * w, up: v.z * w))
            }
        }
        func bounds(_ cells: Grid) -> VectorBounds? {
            guard let p = cells.values.first?.p else { return nil }
            var box = VectorBounds(minX: p.x, minY: p.y, maxX: p.x, maxY: p.y)
            for a in cells.values {
                box.minX = min(box.minX, a.p.x); box.minY = min(box.minY, a.p.y)
                box.maxX = max(box.maxX, a.p.x); box.maxY = max(box.maxY, a.p.y)
            }
            return box
        }
        func nearest(_ p: Point2, from original: Point2, in cells: Grid) -> VectorCell? {
            let key = cell(p)
            var best: VectorCell?
            var distance = Double.infinity, unshiftedDistance = Double.infinity
            for x in (key.x - 1)...(key.x + 1) {
                for y in (key.y - 1)...(key.y + 1) {
                    let k = VectorCell(x, y)
                    guard let a = cells[k] else { continue }
                    let d = p.distance(to: a.p)
                    guard d <= config.maxDistanceCm else { continue }
                    let u = original.distance(to: a.p)
                    // Break equidistant probe ties in both directions using unshifted distance.
                    if d < distance - 1e-6 || (abs(d - distance) <= 1e-6 && u < unshiftedDistance - 1e-6) {
                        best = k
                        distance = d
                        unshiftedDistance = u
                    }
                }
            }
            return best
        }
        func match(_ a: Grid, _ b: Grid, shift: Point2 = .zero) -> [VectorCell: FusionVec3] {
            var errors: [VectorCell: FusionVec3] = [:]
            for (key, point) in a {
                guard let nearestKey = nearest(point.p + shift, from: point.p, in: b), let ref = b[nearestKey],
                      nearest(ref.p - shift, from: ref.p, in: a) == key else { continue }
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
        func contrast(_ a: Grid, _ b: Grid, aBox: VectorBounds, bBox: VectorBounds, baseline: [VectorCell: FusionVec3]) -> Double? {
            guard config.probeCm > config.maxDistanceCm,
                  config.probeCm / config.cellCm < 1e12 else { return nil }
            var differences: [Double] = []
            for i in 0..<8 {
                let angle = Double(i) * .pi / 4
                let shift = Point2(config.probeCm * cos(angle), config.probeCm * sin(angle))
                guard aBox.overlaps(bBox, shift: shift, tolerance: config.maxDistanceCm) else { continue }
                let shifted = match(a, b, shift: shift)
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
            .compactMapValues { segments -> (grid: Grid, box: VectorBounds)? in
                let cells = grid(segments.flatMap(\.vectors))
                return bounds(cells).map { (cells, $0) }
            }
        return pieces.map { piece in
            let a = grid(piece.vectors)
            let peers = references.keys.filter { $0 != piece.session }.sorted()
            guard !piece.deleted, let aBox = bounds(a), !peers.isEmpty else { return VectorCheck(status: .unavailable) }
            var check = VectorCheck(status: .inconclusive)
            var matched = Set<VectorCell>()
            var residuals: [Double] = [], x: [Double] = [], y: [Double] = [], up: [Double] = [], contrasts: [Double] = []
            for peer in peers {
                guard let b = references[peer], aBox.overlaps(b.box, tolerance: config.maxDistanceCm) else { continue }
                let errors = match(a, b.grid)
                matched.formUnion(errors.keys)
                guard errors.count >= config.minCells, let score = median(errors.values.map(\.norm)),
                      let mx = median(errors.values.map(\.x)), let my = median(errors.values.map(\.y)),
                      let mz = median(errors.values.map(\.z)) else { continue }
                check.pairCount += 1
                residuals.append(score)
                x.append(mx); y.append(my); up.append(mz)
                let texture = contrast(a, b.grid, aBox: aBox, bBox: b.box, baseline: errors)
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
