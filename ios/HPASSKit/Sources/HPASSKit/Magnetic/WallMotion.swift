import Foundation

/// A weak spatial prior on the *open* side of the final navigation raster.
/// Cache the radial potential once per geometry; zero outside the clearance band.
struct WallClearancePrior {
    private let map: WalkableMap
    private let bandCm: Double
    private let values: [Float]

    init(_ map: WalkableMap) {
        self.map = map
        let band = min(50, 2 * map.cellCm)
        bandCm = band
        // Distance from an open cell centre to the nearest point of a blocked
        // cell (including diagonal corners), not the distance between centres.
        var offsets: [(dx: Int, dy: Int, value: Float)] = []
        for dy in -2...2 {
            for dx in -2...2 where dx != 0 || dy != 0 {
                let gap = hypot(max(0, Double(abs(dx)) - 0.5), max(0, Double(abs(dy)) - 0.5)) * map.cellCm
                if gap < band {
                    offsets.append((dx, dy, Float(-log(2.0) * (1 - gap / band))))
                }
            }
        }
        offsets.sort { $0.value < $1.value }
        var grid = [Float](repeating: 0, count: map.rows * map.cols)
        for k in grid.indices where map.isWalkable(index: k) {
            let x = k % map.cols, y = k / map.cols
            for o in offsets {
                let i = x + o.dx, j = y + o.dy
                if i < 0 || i >= map.cols || j < 0 || j >= map.rows || !map.isWalkable(index: j * map.cols + i) {
                    grid[k] = o.value
                    break
                }
            }
        }
        values = grid
    }

    private func index(at p: Point2) -> Int? {
        let x = p.x / map.cellCm, y = p.y / map.cellCm
        guard x >= 0, x < Double(map.cols), y >= 0, y < Double(map.rows) else { return nil }
        return Int(y) * map.cols + Int(x)
    }

    func logChange(from a: Point2, to b: Point2, along course: Point2?) -> Double {
        let i = index(at: a), j = index(at: b)
        guard i != j else { return 0 }
        let start = i.map { Double(values[$0]) } ?? 0
        let end = j.map { Double(values[$0]) } ?? 0
        guard let course, start != 0 || end != 0 else { return end - start }
        let length = course.length
        guard length > 0 else { return 0 }
        let span = course * (bandCm / length)
        func onCourse(_ value: Double, _ index: Int?) -> Double {
            guard value != 0, let k = index else { return 0 }
            let center = Point2((Double(k % map.cols) + 0.5) * map.cellCm,
                                (Double(k / map.cols) + 0.5) * map.cellCm)
            // Test both directions on the intended stride axis: reversing a step
            // refunds entry. A parallel wall beside a clear lane is not evidence.
            return map.isRouteSegmentClear(from: center - span, to: center + span) ? 0 : value
        }
        return onCourse(end, j) - onCourse(start, i)
    }
}

struct WallMotionContact {
    enum Obstacle: String { case wall, furniture, unknown }
    enum Approach: String { case grazing, headOn = "head_on", unknown }
    var obstacle: Obstacle = .unknown
    var approach: Approach = .unknown
    var tangent: Point2?
}

struct WallMotionDiagnostic {
    var contact: WallMotionContact?
    var slideAttempted = false
    var lateralAttempted = false
    var belowGlobalRetryGate = false

    mutating func record(_ result: WallMotionResult) {
        contact = result.contact
        recordAttempts(result)
    }

    mutating func recordAttempts(_ result: WallMotionResult) {
        slideAttempted = slideAttempted || result.slideAttempted
        lateralAttempted = lateralAttempted || result.lateralAttempted
    }
}

struct WallMotionResult {
    var point: Point2?
    var contact: WallMotionContact
    var slideAttempted = false
    var lateralAttempted = false
}

/// Local faces for PDR collision response. Faces only supply an angle; the navigation
/// raster and door checks remain authoritative about which segments are traversable.
struct WallMotionFaces {
    struct Face {
        let a: Point2
        let tangent: Point2
        let length: Double
        let obstacle: WallMotionContact.Obstacle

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
        func faces(_ polygons: [[Point2]], as obstacle: WallMotionContact.Obstacle) -> [Face] {
            polygons.flatMap { polygon -> [Face] in
                guard polygon.count >= 3 else { return [] }
                return polygon.indices.compactMap { i in
                    let a = polygon[i], v = polygon[(i + 1) % polygon.count] - a
                    let length = v.length
                    guard length.isFinite, length > 0.01 else { return nil }
                    return Face(a: a, tangent: v * (1 / length), length: length, obstacle: obstacle)
                }
            }
        }
        func rect(_ center: Point2, _ width: Double, _ height: Double, _ degrees: Double, _ margin: Double) -> [Point2] {
            let r = degrees * .pi / 180
            let x = Point2(cos(r), sin(r)) * (width / 2 + margin)
            let y = Point2(-sin(r), cos(r)) * (height / 2 + margin)
            return [center - x - y, center + x - y, center + x + y, center - x + y]
        }
        solids = faces(walls.map { rect($0.center, $0.width, $0.thickness, $0.rotationDeg, wallMargin) }, as: .wall)
            + faces(furniture.map { rect(Point2($0.x, $0.y), $0.width, $0.height, $0.rotation, furnitureMargin) }, as: .furniture)
            + faces(obstaclePolygons, as: .unknown)
        outlines = faces(floor, as: .wall)
    }

    func contact(at contact: Point2, tolerance: Double, intended: Point2) -> WallMotionContact {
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
            }) { return WallMotionContact(obstacle: face.obstacle) }
            let along = abs(intended.dot(face.tangent))
            let approach: WallMotionContact.Approach = along >= max(1, 0.55 * intended.length) ? .grazing : .headOn
            return WallMotionContact(obstacle: face.obstacle, approach: approach, tangent: face.tangent)
        }
        return WallMotionContact()
    }
}

/// A legal, unslid particle stride near the anchor and its weight *before* collision scoring.
struct WallLaneStride {
    let origin: Point2
    let motion: Point2
    let mass: Double
}

extension WalkableMap {
    /// A successful stride beside a wall end is not necessarily legal from the
    /// reported anchor. Move toward its supported lane first; don't cut the corner.
    func supportedWallLaneStep(from anchor: Point2, reportedAt last: Point2, intended: Point2,
                               tangent: Point2, dist: Double, strides: [WallLaneStride],
                               minMass: Double) -> Point2? {
        let length = intended.length
        guard !strides.isEmpty, dist > 0, length >= 1,
              let rooms, rooms.hasExplicitUnits, let room = rooms.roomIndex(at: anchor),
              rooms.roomIndex(at: last) == room else { return nil }
        let course = intended * (1 / length)
        var mass = [0.0, 0.0], offsetSum = [0.0, 0.0]
        for stride in strides {
            let offset = (stride.origin - anchor).dot(tangent)
            let end = stride.origin + stride.motion
            let forward = (end - anchor).dot(course)
            // A particle lagging behind the anchor may have taken a legal step
            // without getting past the obstruction. That is not a vote for its lane.
            guard abs(offset) >= 0.5 * cellCm, stride.motion.dot(course) >= 0.5 * dist, forward > 0,
                  forward >= length || !wallMotionIsClear(from: anchor, to: anchor + course * forward),
                  rooms.roomIndex(at: stride.origin) == room,
                  rooms.roomIndex(at: end) == room,
                  wallMotionIsClear(from: anchor, to: stride.origin) else { continue }
            let side = offset < 0 ? 0 : 1
            mass[side] += stride.mass
            offsetSum[side] += stride.mass * offset
        }
        let side = mass[0] > mass[1] ? 0 : 1
        guard mass[side] > 0, mass[side] >= minMass, mass[side] >= 2 * mass[1 - side] else { return nil }
        let offset = offsetSum[side] / mass[side]
        let lane = anchor + tangent * offset
        let ahead = lane + course * max(75, length)
        let step = anchor + tangent * min(dist, max(-dist, offset))
        guard rooms.roomIndex(at: lane) == room, rooms.roomIndex(at: ahead) == room,
              rooms.roomIndex(at: step) == room, last.distance(to: step) <= dist + 1e-6,
              wallMotionIsClear(from: anchor, to: lane), wallMotionIsClear(from: lane, to: ahead),
              wallMotionIsClear(from: last, to: step) else { return nil }
        return step
    }

    /// One of twelve joint hypotheses in the contact frame. The offset is a
    /// same-room correction, not a step. Require at least a stride of clear path
    /// on the particle's own perturbed course (including its phone-to-walk offset).
    func wallFlankProposal(from origin: Point2, anchor: Point2, tangent: Point2,
                           intended: Point2, sample: Int) -> (point: Point2, turn: Double)? {
        let shift = (sample / 2).isMultiple(of: 2) ? 50.0 : 100.0
        let sign = sample.isMultiple(of: 2) ? 1.0 : -1.0
        let turn = Double((sample / 4) % 3 - 1) * (Double.pi / 9)
        let point = origin + tangent * (sign * shift)
        let heading = atan2(intended.y, intended.x) + turn
        let ahead = point + Point2(cos(heading), sin(heading)) * max(75, intended.length)
        guard point.distance(to: anchor) <= 100.000001, let rooms,
              let room = rooms.roomIndex(at: anchor), rooms.roomIndex(at: origin) == room,
              rooms.roomIndex(at: point) == room, wallMotionIsClear(from: origin, to: point),
              wallMotionIsClear(from: anchor, to: point), wallMotionIsClear(from: point, to: ahead)
        else { return nil }
        return (point, turn)
    }

    /// Strict supercover and actual doors, including when the raster has an implicit unit boundary.
    func wallMotionIsClear(from a: Point2, to b: Point2) -> Bool {
        isRouteSegmentClear(from: a, to: b) && !(rooms?.routeCrossesWithoutDoor(from: a, to: b) ?? false)
    }

    /// A missed doorway, not a navigation search. Try bends only in real door/opening
    /// cells within 2 m of the last report. Both chords must be legal; never publish
    /// their diagonal. If furniture blocks either leg, try another cell or abstain.
    func localDoorRoute(from a: Point2, toward b: Point2) -> (bend: Point2, landing: Point2)? {
        guard let rooms, rooms.hasExplicitUnits, let src = rooms.roomIndex(at: a),
              let dst = rooms.roomIndex(at: b), src != dst, a.distance(to: b) <= 600 else { return nil }
        let col = Int(a.x / cellCm), row = Int(a.y / cellCm)
        let r = Int(ceil(200 / cellCm))
        var route: (bend: Point2, landing: Point2)?
        var bestGap = Double.infinity, shortest = Double.infinity
        for j in max(0, row - r)...min(rows - 1, row + r) {
            for i in max(0, col - r)...min(cols - 1, col + r) {
                let p = Point2((Double(i) + 0.5) * cellCm, (Double(j) + 0.5) * cellCm)
                let first = a.distance(to: p), second = p.distance(to: b)
                let gap = max(0, second - 300)
                guard first <= 200, gap <= 100, gap < bestGap || (gap == bestGap && first + second < shortest),
                      let d = rooms.doorIndex(at: p), d < rooms.doors.count,
                      rooms.doorRooms[d].contains(src), rooms.doorRooms[d].contains(dst),
                      wallMotionIsClear(from: a, to: p), wallMotionIsClear(from: p, to: b) else { continue }
                let end = gap > 0 ? p + (b - p) * (300 / second) : b
                guard rooms.roomIndex(at: end) == dst, wallMotionIsClear(from: p, to: end) else { continue }
                bestGap = gap
                shortest = first + second
                route = (p, end)
            }
        }
        return route
    }

    /// Identify the first obstruction from the walkable side, not the edge nearest the endpoint.
    func wallMotionContact(from start: Point2, toward proposed: Point2, intended: Point2) -> WallMotionContact {
        guard let faces = wallMotionFaces, isWalkable(start), intended.length >= 1 else { return WallMotionContact() }
        var lo = 0.0, hi = 1.0
        let delta = proposed - start
        for _ in 0..<6 {
            let mid = (lo + hi) / 2
            if wallMotionIsClear(from: start, to: start + delta * mid) { lo = mid } else { hi = mid }
        }
        let contact = start + delta * ((lo + hi) / 2)
        return faces.contact(at: contact, tolerance: 1.1 * cellCm, intended: intended)
    }

    /// Call only for a blocked proposal. Head-on motion has no usable tangent; optional
    /// lateral clearance does not change this rule and never crosses to the other side.
    func wallMotionSlide(from start: Point2, toward proposed: Point2, intended: Point2,
                         jitterCm: Double = 0, retryShiftCm: Double? = nil) -> WallMotionResult {
        let contact = wallMotionContact(from: start, toward: proposed, intended: intended)
        var result = WallMotionResult(point: nil, contact: contact)
        guard contact.approach == .grazing, let tangent = contact.tangent else { return result }
        result.slideAttempted = true
        let along = tangent * intended.dot(tangent)
        let normal = Point2(-tangent.y, tangent.x)
        let projected = start + along
        if wallMotionIsClear(from: start, to: projected) {
            let jittered = projected + normal * jitterCm
            result.point = jitterCm != 0 && wallMotionIsClear(from: start, to: jittered) ? jittered : projected
            return result
        }
        guard let shift = retryShiftCm else { return result }
        // The normal component of the rejected move tells which side is away from the contact.
        let inward = (proposed - start).dot(normal)
        guard abs(inward) > 1 else { return result }
        result.lateralAttempted = true
        let base = start + normal * (inward > 0 ? -shift : shift)
        let target = base + along
        guard wallMotionIsClear(from: start, to: base), wallMotionIsClear(from: base, to: target),
              wallMotionIsClear(from: start, to: target) else { return result }
        result.point = target
        return result
    }
}
