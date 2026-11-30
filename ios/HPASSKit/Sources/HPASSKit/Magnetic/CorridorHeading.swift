import Foundation

/// A local, undirected axis only where two long structural walls bound a narrow strip.
/// Do not infer directions from furniture, the building outline alone or a global grid.
struct CorridorHeadingMap {
    private struct Strip {
        let axis: Point2
        let normal: Point2
        let angle: Double
        let along: ClosedRange<Double>
        let across: ClosedRange<Double>
    }

    private let axes: [Float]

    init?(rooms: RoomGraph) {
        let walls = rooms.walls.filter {
            $0.width.isFinite && $0.width >= 300 && $0.rotationDeg.isFinite
                && $0.thickness.isFinite && $0.thickness >= 0
                && $0.center.x.isFinite && $0.center.y.isFinite
        }
        var strips: [Strip] = []
        for (i, a) in walls.enumerated() {
            let angle = a.rotationDeg * .pi / 180
            let axis = Point2(cos(angle), sin(angle))
            let normal = Point2(-axis.y, axis.x)
            for b in walls.dropFirst(i + 1) {
                let skew = Self.axisDifference(b.rotationDeg * .pi / 180 - angle)
                guard abs(skew) <= 5 * .pi / 180 else { continue }
                let p = a.center.dot(axis), q = b.center.dot(axis)
                let r = b.width / 2 * cos(skew)
                let lo = max(p - a.width / 2, q - r)
                let hi = min(p + a.width / 2, q + r)
                guard hi - lo >= 300 else { continue }
                // Reject tapered pairs whose width changes by more than a map cell
                // over the proposed support; the strip uses a single normal.
                let taper = max(abs(lo - q), abs(hi - q)) * abs(tan(skew))
                guard taper <= 25 else { continue }
                let s = a.center.dot(normal), t = b.center.dot(normal)
                let aFace = a.thickness / 2, bFace = b.thickness / 2
                let lower = s < t ? s + aFace : t + bFace
                let upper = s < t ? t - bFace : s - aFace
                guard (90...350).contains(upper - lower) else { continue }
                strips.append(Strip(axis: axis, normal: normal, angle: angle,
                                    along: (lo + 80)...(hi - 80), across: lower...upper))
            }
        }
        guard !strips.isEmpty else { return nil }
        var grid = [Float](repeating: .nan, count: rooms.cols * rooms.rows)
        for k in grid.indices where rooms.isOpen(index: k) {
            let p = Point2((Double(k % rooms.cols) + 0.5) * rooms.cellCm,
                           (Double(k / rooms.cols) + 0.5) * rooms.cellCm)
            var localAxis: Double?
            for s in strips where s.along.contains(p.dot(s.axis)) && s.across.contains(p.dot(s.normal)) {
                if let a = localAxis, abs(Self.axisDifference(s.angle - a)) > 10 * .pi / 180 {
                    localAxis = nil  // crossing strips: no unique axis
                    break
                }
                localAxis = s.angle
            }
            guard let a = localAxis, rooms.doorIndex(at: p) == nil,
                  !rooms.doors.contains(where: { $0.center.distance(to: p) <= 120 + $0.width / 2 }) else { continue }
            grid[k] = Float(a)
        }
        guard grid.contains(where: { $0.isFinite }) else { return nil }
        axes = grid
    }

    func axis(at p: Point2, rooms: RoomGraph) -> Double? {
        guard let i = rooms.index(p), axes[i].isFinite else { return nil }
        return Double(axes[i])
    }

    /// Wrap modulo π, preserving the sign of a local correction to the nearest direction.
    static func axisDifference(_ a: Double) -> Double {
        let twice = 2 * a
        return atan2(sin(twice), cos(twice)) / 2
    }
}

struct StraightHeadingMotion {
    private var reference: Point2? = nil
    private var distanceCm = 0.0

    mutating func observe(_ delta: Point2, distance: Double) -> Bool {
        guard distance.isFinite, distance > 0, distance <= 100 else {
            self = Self()
            return false
        }
        let direction = delta * (1 / distance)
        if let ref = reference, ref.dot(direction) >= cos(15 * .pi / 180) {
            distanceCm = min(200, distanceCm + distance)
        } else {
            reference = direction
            distanceCm = distance
        }
        return distanceCm >= 200
    }
}
