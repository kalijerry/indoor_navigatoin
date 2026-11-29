import XCTest
@testable import HPASSKit

final class RoomTraversalTests: XCTestCase {
    private func room(_ id: String, _ x0: Double, _ x1: Double, _ y0: Double, _ y1: Double) -> MapUnit {
        MapUnit(id: id, polygon: [Point2(x0, y0), Point2(x1, y0), Point2(x1, y1), Point2(x0, y1)])
    }

    private func door(_ x: Double, _ y: Double, depth: Double = 6) -> MapRect {
        MapRect(center: Point2(x, y), width: 8, thickness: depth, rotationDeg: 90)
    }

    private func graph(_ units: [MapUnit], doors: [MapRect] = []) -> RoomGraph {
        var config = RoomGraph.Config()
        config.cellCm = 10
        config.doorDepthCm = 6
        return RoomGraph(units: units, doors: doors, walls: [], obstacles: [],
                         widthCm: 70, heightCm: 30, config: config)
    }

    private func check(_ graph: RoomGraph, _ a: Point2, _ b: Point2, rejected: Bool,
                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(graph.routeCrossesWithoutDoor(from: a, to: b), rejected, file: file, line: line)
        XCTAssertEqual(graph.routeCrossesWithoutDoor(from: b, to: a), rejected, file: file, line: line)
    }

    func testBriefVisitToIntermediateRoom() {
        // The path starts and ends in the hall, but briefly enters the small room
        // at x = 10 before it leaves at y = 10. No door connects the two.
        let grid = graph([room("room", 10, 20, 0, 10), room("hall", 0, 30, 0, 30)])
        check(grid, Point2(5, 5), Point2(18, 17), rejected: true)
        // A corner contact alone does not constitute entering the other room.
        check(grid, Point2(5, 5), Point2(15, 15), rejected: false)
    }

    func testArrivalOutsideRasterChecksTheMappedPortionInBothDirections() {
        let rooms = [room("A", 0, 30, 0, 30), room("B", 30, 70, 0, 30)]
        let closed = graph(rooms)
        let start = Point2(15, 15), atEdge = Point2(70, 15), outside = Point2(85, 15)
        check(closed, start, atEdge, rejected: true)
        check(closed, start, outside, rejected: true)
        check(closed, Point2(65, 15), outside, rejected: false)
        check(closed, Point2(15, 15), Point2(-5, 15), rejected: false)
        let open = graph(rooms, doors: [door(35, 15)])
        check(open, start, outside, rejected: false)
        for (graph, expected) in [(closed, false), (open, true)] {
            let planner = RoutePlanner(shelves: [], crosses: [], walkable: WalkableMap(rooms: graph))
            XCTAssertEqual(planner.isLineClear(from: start, to: outside), expected)
            XCTAssertEqual(planner.isLineClear(from: outside, to: start), expected)
        }
    }

    func testTouchingDoorCornerDoesNotAuthorizeCrossing() {
        let grid = graph([room("A", 0, 10, 0, 30), room("B", 10, 30, 0, 30)], doors: [door(15, 5)])
        XCTAssertEqual(grid.doorRooms, [[0, 1]])
        check(grid, Point2(5, 5), Point2(15, 15), rejected: true)
        check(grid, Point2(5, 5), Point2(15, 5), rejected: false)
    }

    func testEachRoomTransitionNeedsItsOwnDoor() {
        let rooms = [room("A", 0, 20, 0, 30), room("B", 20, 50, 0, 30), room("C", 50, 70, 0, 30)]
        let first = door(20, 5, depth: 12)
        let aligned = graph(rooms, doors: [first, door(50, 5, depth: 12)])
        let staggered = graph(rooms, doors: [first, door(50, 25, depth: 12)])
        XCTAssertEqual(aligned.doorRooms, [[0, 1], [1, 2]])
        check(aligned, Point2(5, 5), Point2(65, 5), rejected: false)
        check(staggered, Point2(5, 5), Point2(65, 5), rejected: true)
    }

    func testUnlabelledDoorGapAsEndpoint() {
        let rooms = [room("A", 0, 20, 10, 20), room("B", 30, 50, 10, 20), room("C", 20, 30, 20, 30)]
        let grid = graph(rooms, doors: [door(25, 15)])
        let gap = Point2(25, 15)
        XCTAssertNil(grid.roomId(at: gap))
        XCTAssertEqual(grid.doorIndex(at: gap), 0)
        XCTAssertEqual(grid.doorRooms, [[0, 1]])
        check(grid, Point2(15, 15), gap, rejected: false)
        check(grid, gap, Point2(35, 15), rejected: false)
        // Splitting a movement in the doorway must not provide a way into C.
        check(grid, gap, Point2(25, 25), rejected: true)
    }
}
