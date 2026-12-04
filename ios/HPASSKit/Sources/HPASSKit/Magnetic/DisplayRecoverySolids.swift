import Foundation

/// Continuous, veto-only geometry for bounded display corrections. The normal
/// raster/room transition tests must still pass. A body smaller than one grid
/// cell (or an off-jamb strip of a door cell) cannot be assumed traversable.
struct DisplayRecoverySolids {
    fileprivate struct Bounds {
        var minX = Double.infinity, minY = Double.infinity
        var maxX = -Double.infinity, maxY = -Double.infinity

        init(_ points: [Point2]) {
            for p in points {
                minX = min(minX, p.x); maxX = max(maxX, p.x)
                minY = min(minY, p.y); maxY = max(maxY, p.y)
            }
        }

        func overlaps(_ b: Bounds) -> Bool {
            minX <= b.maxX && maxX >= b.minX && minY <= b.maxY && maxY >= b.minY
        }
    }

    fileprivate struct SolidPolygon {
        let vertices: [Point2]
        let bounds: Bounds

        func blocks(_ a: Point2, _ b: Point2) -> Bool {
            if pointInPolygon(a, vertices) || pointInPolygon(b, vertices) { return true }
            for i in vertices.indices {
                let c = vertices[i], d = vertices[(i + 1) % vertices.count]
                // junctions also handles collinear overlap and shared vertices;
                // retain explicit endpoint checks for zero-length chords.
                if RouteGeometry.distance(a, toSegment: c, d) <= 1e-7
                    || RouteGeometry.distance(b, toSegment: c, d) <= 1e-7
                    || !RouteGeometry.junctions(a, b, c, d, tolerance: 1e-7).isEmpty { return true }
            }
            return false
        }
    }

    fileprivate struct Rectangle {
        let center, u, v: Point2
        let halfWidth, halfDepth: Double

        init(_ r: MapRect, inset: Double = 0, depth: Double = 0) {
            center = r.center
            (u, v) = RouteGeometry.rectAxes(rotationDeg: r.rotationDeg)
            halfWidth = max(0, r.width / 2 - inset)
            halfDepth = max(depth, r.thickness) / 2
        }

        /// Keep the entire closed interval where a chord touches the actual
        /// wall, including a tangent/endpoint or a zero-length chord.
        func intersection(_ a: Point2, _ b: Point2) -> ClosedRange<Double>? {
            var lo = 0.0, hi = 1.0
            let offset = a - center, motion = b - a
            for (axis, limit) in [(u, halfWidth), (v, halfDepth)] {
                let start = offset.dot(axis), delta = motion.dot(axis)
                if delta == 0 {
                    if abs(start) > limit { return nil }
                } else {
                    let x = (-limit - start) / delta, y = (limit - start) / delta
                    lo = max(lo, min(x, y)); hi = min(hi, max(x, y))
                    if lo > hi { return nil }
                }
            }
            return lo...hi
        }

        func insideAperture(_ p: Point2) -> Bool {
            let offset = p - center
            // Touching a jamb isn't inside it. No raster rounding/minimum
            // single-cell opening width is applied to the physical aperture.
            return abs(offset.dot(u)) < halfWidth && abs(offset.dot(v)) <= halfDepth
        }
    }

    fileprivate struct Wall {
        let rect: Rectangle
        let bounds: Bounds
        let openings: [Rectangle]

        func blocks(_ a: Point2, _ b: Point2) -> Bool {
            guard let span = rect.intersection(a, b) else { return false }
            let enter = a + (b - a) * span.lowerBound, exit = a + (b - a) * span.upperBound
            // A rectangle is convex. Both extremes in the SAME matching
            // aperture guarantee coverage of the whole wall intersection.
            return !openings.contains { $0.insideAperture(enter) && $0.insideAperture(exit) }
        }
    }

    private let polygons: [SolidPolygon]
    private let walls: [Wall]

    init(polygons: [[Point2]], walls: [MapRect], doors: [MapRect], config: RoomGraph.Config) {
        self.polygons = polygons.filter { $0.count >= 3 }.map { SolidPolygon(vertices: $0, bounds: Bounds($0)) }
        self.walls = walls.map { raw in
            let wall = Rectangle(raw)
            let openings = doors.compactMap { door -> Rectangle? in
                let opening = Rectangle(door, inset: max(0, config.doorInsetCm), depth: config.doorDepthCm)
                let offset = door.center - wall.center
                // Associate by physical placement, not proximity to an inflated
                // raster portal. Both raw jambs must align with this wall's
                // strip (allow the measured thickness of the door itself).
                let normalExtent = wall.halfDepth + max(0, door.thickness) / 2
                let jambDrift = abs(opening.u.dot(wall.v)) * door.width / 2
                // The physical door can straddle the ends of two collinear
                // wall segments. Their measured longitudinal intervals must
                // overlap; the door centre need not be inside both segments.
                let alongExtent = abs(opening.u.dot(wall.u)) * opening.halfWidth
                guard opening.halfWidth > 0,
                      abs(offset.dot(wall.u)) <= wall.halfWidth + alongExtent,
                      abs(offset.dot(wall.v)) + jambDrift <= normalExtent + 1e-7,
                      abs(opening.u.dot(wall.u)) > abs(opening.u.dot(wall.v)) else { return nil }
                return opening
            }
            let bounds = Bounds(RouteGeometry.rectCorners(center: raw.center, width: raw.width,
                                                           height: raw.thickness, rotationDeg: raw.rotationDeg))
            return Wall(rect: wall, bounds: bounds, openings: openings)
        }
    }

    /// Filter once per posterior, not once over the whole map per particle.
    func near(_ center: Point2, radius: Double) -> (Point2, Point2) -> Bool {
        let area = Bounds([center - Point2(radius, radius), center + Point2(radius, radius)])
        let ps = polygons.filter { $0.bounds.overlaps(area) }
        let ws = walls.filter { $0.bounds.overlaps(area) }
        return { a, b in
            let chord = Bounds([a, b])
            return ps.contains { $0.bounds.overlaps(chord) && $0.blocks(a, b) }
                || ws.contains { $0.bounds.overlaps(chord) && $0.blocks(a, b) }
        }
    }
}
