import Foundation
import XCTest
@testable import HPASSKit

/// 房间扫描出的椅子：仍是实物（射线测距用），但不挡走路（`StoreMap.motionObstacles`）。
final class MovableFurnitureTests: XCTestCase {
    func testChairIsMovableOtherFurnitureIsNot() {
        XCTAssertTrue(ShelfClassifier.isMovable(code: "Room-chair-4"))
        XCTAssertTrue(ShelfClassifier.isMovable(code: "room-Chair-12"))
        XCTAssertFalse(ShelfClassifier.isMovable(code: "Room-table-4"))
        XCTAssertFalse(ShelfClassifier.isMovable(code: "Room-storage-1"))
        XCTAssertFalse(ShelfClassifier.isMovable(code: "Shelf-001-08"))
        XCTAssertFalse(ShelfClassifier.isMovable(code: "chair"))
    }

    func testChairDoesNotBlockRoomGraphButTableDoes() throws {
        let data = Data("""
            {"width":600,"height":400,"floorPolygons":[[50,50,550,50,550,350,50,350]],
             "units":[{"id":"R","category":"room","polygon":[50,50,550,50,550,350,50,350]}],
             "mapElementList":[
               {"shapeType":"MapShelf","code":"Room-table-1","x":100,"y":100,"width":100,"height":60,"rotation":0,"heightCm":75},
               {"shapeType":"MapShelf","code":"Room-chair-1","x":350,"y":100,"width":50,"height":50,"rotation":0,"heightCm":85}]}
            """.utf8)
        let map = try StoreDataLoader.loadMap(data)
        XCTAssertEqual(map.physicalShelves.count, 2)
        XCTAssertEqual(map.motionObstacles.map(\.code), ["Room-table-1"])
        let g = try XCTUnwrap(RoomGraph(map: map))
        XCTAssertFalse(g.isOpen(Point2(150, 130)))     // 桌子本体
        XCTAssertTrue(g.isOpen(Point2(375, 125)))      // 椅子本体：能走
        let w = try XCTUnwrap(WalkableMap(roomsOf: map))
        XCTAssertTrue(w.wallMotionIsClear(from: Point2(300, 125), to: Point2(450, 125)))
        XCTAssertFalse(w.wallMotionIsClear(from: Point2(60, 130), to: Point2(250, 130)))
    }
}
