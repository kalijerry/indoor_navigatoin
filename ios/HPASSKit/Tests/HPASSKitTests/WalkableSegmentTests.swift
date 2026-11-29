import XCTest
@testable import HPASSKit

final class WalkableSegmentTests: XCTestCase {
    // A 3 × 3 raster with a single blocked cell. Move the obstacle, not the ray,
    // to test whether each individual cell in the supercover is necessary.
    private func map(blockedColumn col: Int, row: Int) -> WalkableMap {
        let floor = [Point2(0, 0), Point2(30, 0), Point2(30, 30), Point2(0, 30)]
        let shelf = ShelfRect(code: "obstacle", x: Double(col * 10 + 5), y: Double(row * 10 + 5),
                              width: 8, height: 8, rotation: 0)
        return WalkableMap(floor: [floor], obstacles: [shelf], widthCm: 30, heightCm: 30,
                           cellCm: 10, marginCm: 0)
    }

    func testShortGrazeAndDiagonalCorner() {
        let grid = map(blockedColumn: 1, row: 0)
        let a = Point2(5, 5)
        XCTAssertFalse(grid.isRouteSegmentClear(from: a, to: Point2(18, 17))) // Clips the shelf between old sample points.
        XCTAssertFalse(grid.isRouteSegmentClear(from: a, to: Point2(15, 15))) // Crosses its corner exactly.
        XCTAssertTrue(grid.isRouteSegmentClear(from: a, to: Point2(17, 18)))  // Passes on the clear side.
        XCTAssertFalse(grid.isRouteSegmentClear(from: a, to: Point2(10, 10))) // The endpoint belongs to a diagonally adjacent cell.
        XCTAssertTrue(grid.isSegmentClear(from: a, to: Point2(18, 17))) // The localization sampler retains its calibrated behavior.
    }

    func testNearCornerStaysOnItsOwnSide() {
        let grid = map(blockedColumn: 1, row: 0)
        let a = Point2(2, 6)
        for (y, clear) in [(Double(18).nextDown, false), (18.0, false), (Double(18).nextUp, true)] {
            let b = Point2(26, y)
            XCTAssertEqual(grid.isRouteSegmentClear(from: a, to: b), clear)
            XCTAssertEqual(grid.isRouteSegmentClear(from: b, to: a), clear)
        }
    }

    func testEdgeFollowingAndInvalidEndpoints() {
        let grid = map(blockedColumn: 0, row: 1)
        // The x = 10 grid line belongs to column 1, just as for point lookups.
        XCTAssertTrue(grid.isRouteSegmentClear(from: Point2(10, 5), to: Point2(10, 25)))
        let justLeft = Double(10).nextDown
        XCTAssertFalse(grid.isRouteSegmentClear(from: Point2(justLeft, 5), to: Point2(justLeft, 25)))
        let p = Point2(5, 5)
        XCTAssertTrue(grid.isRouteSegmentClear(from: p, to: p))
        let blocked = Point2(5, 15)
        XCTAssertFalse(grid.isRouteSegmentClear(from: blocked, to: blocked))
        for invalid in [Point2(-1, 5), Point2(5, 30), Point2(.nan, 5), Point2(5, .infinity),
                        Point2(-.infinity, 5), Point2(.greatestFiniteMagnitude, 5)] {
            XCTAssertFalse(grid.isRouteSegmentClear(from: p, to: invalid))
            XCTAssertFalse(grid.isRouteSegmentClear(from: invalid, to: p))
        }
    }

    // Independent oracle: clip the line against one obstacle rectangle. A hit in
    // the open interval (0, 1) includes a single corner. Parallel lines and the
    // endpoints use half-open ownership. A diagonal at an endpoint must also satisfy A* adjacency.
    private func hitsCell(from a: Point2, to b: Point2, col: Int, row: Int) -> Bool {
        let x = Double(col * 10), y = Double(row * 10)
        func owns(_ p: Point2) -> Bool { p.x >= x && p.x < x + 10 && p.y >= y && p.y < y + 10 }
        if owns(a) || owns(b) { return true }
        func diagonalEndpointTouches(_ p: Point2, toward q: Point2) -> Bool {
            guard p.x.truncatingRemainder(dividingBy: 10) == 0, p.y.truncatingRemainder(dividingBy: 10) == 0,
                  q.x < p.x, q.y < p.y else { return false }
            return (x + 10 == p.x && y == p.y) || (x == p.x && y + 10 == p.y)
        }
        if diagonalEndpointTouches(a, toward: b) || diagonalEndpointTouches(b, toward: a) { return true }
        var enter = 0.0, leave = 1.0
        func clip(origin: Double, delta: Double, lower: Double) -> Bool {
            if delta == 0 { return origin >= lower && origin < lower + 10 }
            let t0 = (lower - origin) / delta, t1 = (lower + 10 - origin) / delta
            enter = max(enter, min(t0, t1))
            leave = min(leave, max(t0, t1))
            return enter <= leave
        }
        return clip(origin: a.x, delta: b.x - a.x, lower: x)
            && clip(origin: a.y, delta: b.y - a.y, lower: y)
            && leave > 0 && enter < 1
    }

    func testEveryDirectedPairAgainstRectangleClipping() {
        let coordinates: [Double] = [1, 5, 10, 15, 20, 25, 29]
        let points = coordinates.flatMap { x in coordinates.map { y in Point2(x, y) } }
        var falseClears = 0, falseBlocks = 0, walkableEndpointMisses = 0
        var firstMismatch: String?
        for row in 0..<3 {
            for col in 0..<3 {
                let grid = map(blockedColumn: col, row: row)
                XCTAssertEqual(grid.walkableCellCount, 8)
                for a in points {
                    for b in points {
                        let expected = !hitsCell(from: a, to: b, col: col, row: row)
                        if grid.isRouteSegmentClear(from: a, to: b) != expected {
                            if expected {
                                falseBlocks += 1
                            } else {
                                falseClears += 1
                                if grid.isWalkable(a) && grid.isWalkable(b) { walkableEndpointMisses += 1 }
                            }
                            if firstMismatch == nil { firstMismatch = "\(a) → \(b), obstacle (\(col), \(row))" }
                        }
                    }
                }
            }
        }
        let context = firstMismatch ?? "none"
        XCTAssertEqual(falseClears + falseBlocks, 0, "False clears: \(falseClears) (\(walkableEndpointMisses) with walkable endpoints), "
                       + "false blocks: \(falseBlocks), first: \(context)")
    }
}
