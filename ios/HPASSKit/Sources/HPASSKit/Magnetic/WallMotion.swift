import Foundation

/// Local faces for PDR collision response. Faces only supply an angle; the navigation
/// raster and door checks remain authoritative about which segments are traversable.
struct WallMotionFaces {
    struct Face {
        let a: Point2
        let tangent: Point2
        let length: Double

        func distanceSquared(to p: Point2) -> Double {
            let t = min(length, max(0, (p - a).dot(tangent)))
            let v = p - (a + tangent * t)
            return v.dot(v)
        }
    }

    private let solids: [Face]
    private let outlines: [Face]

    init(floor: [[Point2]], walls: [MapRect] = [], furniture: [ShelfRect],
         obstaclePolygons: [[Point2]] = [], wallMargin: Double = 0, furnitureMargin: Double) {
        func faces(_ polygons: [[Point2]]) -> [Face] {
            polygons.flatMap { polygon -> [Face] in
                guard polygon.count >= 3 else { return [] }
                return polygon.indices.compactMap { i in
                    let a = polygon[i], v = polygon[(i + 1) % polygon.count] - a
                    let length = v.length
                    guard length.isFinite, length > 0.01 else { return nil }
                    return Face(a: a, tangent: v * (1 / length), length: length)
                }
            }
        }
        func rect(_ center: Point2, _ width: Double, _ height: Double, _ degrees: Double, _ margin: Double) -> [Point2] {
            let r = degrees * .pi / 180
            let x = Point2(cos(r), sin(r)) * (width / 2 + margin)
            let y = Point2(-sin(r), cos(r)) * (height / 2 + margin)
            return [center - x - y, center + x - y, center + x + y, center - x + y]
        }
        solids = faces(walls.map { rect($0.center, $0.width, $0.thickness, $0.rotationDeg, wallMargin) }
            + furniture.map { rect(Point2($0.x, $0.y), $0.width, $0.height, $0.rotation, furnitureMargin) }
            + obstaclePolygons)
        outlines = faces(floor)
    }

    func tangent(at contact: Point2, tolerance: Double) -> Point2? {
        // Prefer physical objects to unit boundaries (unit outlines often overlap walls).
        for group in [solids, outlines] {
            var best: Face?
            var distance = tolerance * tolerance
            for face in group {
                let d = face.distanceSquared(to: contact)
                if d < distance { distance = d; best = face }
            }
            guard let face = best else { continue }
            // At a corner with two plausible normals, don't invent a turn.
            let cornerTolerance = distance.squareRoot() + 5
            if group.contains(where: {
                abs($0.tangent.dot(face.tangent)) < 0.90
                    && $0.distanceSquared(to: contact) <= cornerTolerance * cornerTolerance
            }) { return nil }
            return face.tangent
        }
        return nil
    }
}

extension WalkableMap {
    /// Strict supercover and actual doors, including when the raster has an implicit unit boundary.
    func wallMotionIsClear(from a: Point2, to b: Point2) -> Bool {
        isRouteSegmentClear(from: a, to: b) && !(rooms?.routeCrossesWithoutDoor(from: a, to: b) ?? false)
    }

    /// Call only for a blocked proposal. Project the intended (not noisy) course; head-on
    /// motion has no usable tangent. An optional retry adds bounded clearance on the start side.
    func wallMotionSlide(from start: Point2, toward proposed: Point2, intended: Point2,
                         jitterCm: Double = 0, retryShiftCm: Double? = nil) -> Point2? {
        guard let faces = wallMotionFaces, isWalkable(start), intended.length >= 1 else { return nil }
        var lo = 0.0, hi = 1.0
        let delta = proposed - start
        for _ in 0..<6 {
            let mid = (lo + hi) / 2
            if wallMotionIsClear(from: start, to: start + delta * mid) { lo = mid } else { hi = mid }
        }
        let contact = start + delta * ((lo + hi) / 2)
        guard let tangent = faces.tangent(at: contact, tolerance: 1.1 * cellCm) else { return nil }
        let along = tangent * intended.dot(tangent)
        guard along.length >= max(1, 0.55 * intended.length) else { return nil }
        let normal = Point2(-tangent.y, tangent.x)
        let projected = start + along
        if wallMotionIsClear(from: start, to: projected) {
            let jittered = projected + normal * jitterCm
            return jitterCm != 0 && wallMotionIsClear(from: start, to: jittered) ? jittered : projected
        }
        guard let shift = retryShiftCm else { return nil }
        // The normal component of the rejected move tells which side is away from the contact.
        let inward = delta.dot(normal)
        guard abs(inward) > 1 else { return nil }
        let base = start + normal * (inward > 0 ? -shift : shift)
        let target = base + along
        guard wallMotionIsClear(from: start, to: base), wallMotionIsClear(from: base, to: target),
              wallMotionIsClear(from: start, to: target) else { return nil }
        return target
    }
}
