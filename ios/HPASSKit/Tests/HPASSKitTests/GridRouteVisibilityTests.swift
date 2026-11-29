import XCTest
@testable import HPASSKit

final class GridRouteVisibilityTests: XCTestCase {
    private func adjacentRooms(doors: [MapRect]) -> WalkableMap {
        func room(_ id: String, _ left: Double, _ right: Double) -> MapUnit {
            MapUnit(id: id, polygon: [Point2(left, 0), Point2(right, 0), Point2(right, 300), Point2(left, 300)])
        }
        return WalkableMap(units: [room("A", 0, 200), room("B", 200, 400)],
                           doors: doors, walls: [], obstacles: [], widthCm: 400, heightCm: 300)
    }

    func testClosedRoomSeamIsUnreachableDespiteFullyWalkableRaster() {
        let walk = adjacentRooms(doors: [])
        let a = Point2(56, 51), b = Point2(346, 54)
        XCTAssertTrue(walk.isRouteSegmentClear(from: a, to: b))
        XCTAssertNil(GridRouter(walkable: walk).path(from: a, to: b))
        XCTAssertNil(GridRouter(walkable: walk).path(from: b, to: a))
    }

    func testPlannerAndRouteUpdatePreserveDoorDetour() throws {
        let door = MapRect(center: Point2(200, 225), width: 50, thickness: 10, rotationDeg: 90)
        let walk = adjacentRooms(doors: [door])
        let a = Point2(56, 51), b = Point2(346, 54)
        var config = RoutePlannerConfig()
        config.collinearToleranceCm = 1_000  // Force the final shape simplifier to consider every bend.
        let planner = RoutePlanner(shelves: [], crosses: [], walkable: walk, config: config)
        let route = try XCTUnwrap(planner.plan(from: a, targets: [b]))
        let updated = try XCTUnwrap(planner.update(location: a, targets: [b], lastRoute: route))
        for candidate in [route, updated] {
            let points = candidate.nodes.map(\.point)
            XCTAssertEqual(points.first, a)
            XCTAssertEqual(points.last, b)
            XCTAssertEqual(candidate.targetPoints, [b])
            let edges = zip(points, points.dropFirst())
            // Independently intersect the route with the room boundary. The raster doorway is near y=225.
            let crossings = edges.compactMap { p, q -> Double? in
                guard (p.x < 200) != (q.x < 200) else { return nil }
                return p.y + (q.y - p.y) * (200 - p.x) / (q.x - p.x)
            }
            XCTAssertEqual(crossings.count, 1)
            XCTAssertTrue(crossings.allSatisfy { (175...275).contains($0) })
            for (p, q) in edges {
                XCTAssertTrue(walk.isRouteSegmentClear(from: p, to: q))
                XCTAssertFalse(try XCTUnwrap(walk.rooms).routeCrossesWithoutDoor(from: p, to: q))
            }
        }
    }

    func testVisibleRouteReturnsExactSnappedEndpoints() {
        let walk = adjacentRooms(doors: [])
        let g = Point2(151.25, 86.5)
        XCTAssertEqual(GridRouter(walkable: walk).path(from: Point2(-9, 57), to: g),
                       [Point2(12.5, 62.5), g])
    }

    func testGridVertexEndpointCannotEscapeIsolatedDiagonalCell() {
        let floor = [[Point2(0, 0), Point2(25, 0), Point2(25, 25), Point2(0, 25)],
                     [Point2(25, 25), Point2(50, 25), Point2(50, 50), Point2(25, 50)]]
        let walk = WalkableMap(floor: floor, obstacles: [], widthCm: 50, heightCm: 50)
        let router = GridRouter(walkable: walk)
        let vertex = Point2(25, 25), target = Point2(12.5, 12.5)
        XCTAssertTrue(walk.isWalkable(vertex))
        XCTAssertNil(router.path(from: vertex, to: target))
        XCTAssertNil(router.path(from: target, to: vertex))
        let planner = RoutePlanner(shelves: [], crosses: [], walkable: walk)
        XCTAssertFalse(planner.isLineClear(from: vertex, to: target))
        XCTAssertFalse(planner.isLineClear(from: target, to: vertex))
    }
}
