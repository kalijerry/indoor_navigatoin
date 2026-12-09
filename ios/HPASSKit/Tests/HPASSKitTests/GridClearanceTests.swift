import XCTest
@testable import HPASSKit

/// 栅格路线离墙 / 家具留余量（2026-12-09 实测：路线贴着墙角、门框走）。
final class GridClearanceTests: XCTestCase {
    /// L 形走廊（宽 3 m）：先往东 10 m，再往南 8 m。
    private func lCorridor() -> WalkableMap {
        let floor = [[Point2(0, 0), Point2(1300, 0), Point2(1300, 1100), Point2(1000, 1100), Point2(1000, 300), Point2(0, 300)]]
        return WalkableMap(floor: floor, obstacles: [], widthCm: 1400, heightCm: 1200)
    }

    private func minClearance(_ r: GridRouter, _ pts: [Point2]) -> Double {
        zip(pts, pts.dropFirst()).map { r.minClearance(from: $0, to: $1) }.min() ?? 0
    }

    func testRouteKeepsAwayFromInnerCorner() throws {
        let w = lCorridor()
        var shortest = GridRouter(walkable: w)
        shortest.desiredClearanceCm = 0
        let a = Point2(150, 150), b = Point2(1150, 950)
        let p0 = try XCTUnwrap(shortest.path(from: a, to: b))
        let p1 = try XCTUnwrap(GridRouter(walkable: w).path(from: a, to: b))
        // 纯最短路擦着内角（1000, 300）过；留余量的路线离内角远得多
        XCTAssertLessThan(minClearance(shortest, p0), 30)
        XCTAssertGreaterThanOrEqual(minClearance(shortest, p1), 60)
        // 代价是多走一点，但不绕远
        func len(_ p: [Point2]) -> Double { zip(p, p.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) } }
        XCTAssertLessThan(len(p1), len(p0) * 1.15)
        XCTAssertLessThanOrEqual(p1.count, 5)
    }

    func testNarrowDoorStillPassable() throws {
        // 两个房间中间只有 1 m 宽的门洞：余量要求不能把路堵死
        let floor = [[Point2(0, 0), Point2(500, 0), Point2(500, 200), Point2(600, 200), Point2(600, 0), Point2(1100, 0),
                      Point2(1100, 500), Point2(600, 500), Point2(600, 300), Point2(500, 300), Point2(500, 500), Point2(0, 500)]]
        let w = WalkableMap(floor: floor, obstacles: [], widthCm: 1100, heightCm: 500)
        let p = try XCTUnwrap(GridRouter(walkable: w).path(from: Point2(100, 50), to: Point2(1000, 50)))
        XCTAssertGreaterThanOrEqual(p.count, 3)
    }

    func testDistanceFieldBasics() {
        let w = lCorridor()
        let r = GridRouter(walkable: w)
        XCTAssertEqual(r.clearance(at: Point2(-10, -10)), 0)
        // 走廊中线离两边各约 1.5 m
        XCTAssertEqual(r.clearance(at: Point2(500, 150)), 150, accuracy: 30)
        XCTAssertLessThan(r.clearance(at: Point2(500, 20)), 40)
    }
}
