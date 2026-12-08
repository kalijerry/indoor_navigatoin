import Foundation
import XCTest
@testable import HPASSKit

/// 发布点转弯顶墙时沿墙找门洞（`MagneticConfig.wallDoorSeek`）。
final class WallDoorSeekTests: XCTestCase {
    // 下面是走廊（y 500–800），上面是房间（y 100–500），中间墙只在 x 700–900 有门。
    private func geometry() -> WalkableMap {
        let corridor = [Point2(0, 500), Point2(1200, 500), Point2(1200, 800), Point2(0, 800)]
        let room = [Point2(0, 100), Point2(1200, 100), Point2(1200, 500), Point2(0, 500)]
        return WalkableMap(units: [MapUnit(id: "corridor", category: "room", polygon: corridor),
                                   MapUnit(id: "room", category: "room", polygon: room)],
                           doors: [MapRect(center: Point2(800, 500), width: 200, thickness: 20, rotationDeg: 0)],
                           walls: [MapRect(center: Point2(350, 500), width: 700, thickness: 10, rotationDeg: 0),
                                   MapRect(center: Point2(1050, 500), width: 300, thickness: 10, rotationDeg: 0)],
                           obstacles: [], widthCm: 1200, heightCm: 900)
    }

    private func localizer(_ map: WalkableMap, at start: Point2, doorSeek: Bool,
                           furnitureDetour: Bool = false) -> MagneticLocalizer {
        let field = MagneticFieldMap(widthCm: 1200, heightCm: 900, cellCm: 50,
                                     cells: Array(repeating: nil, count: 24 * 18),
                                     sigmas: Array(repeating: nil, count: 24 * 18))
        var cfg = MagneticConfig()
        cfg.wallTangentMotion = true
        cfg.wallStallRecovery = true
        cfg.roomConstraints = true
        cfg.wallDoorSeek = doorSeek
        cfg.furnitureDetour = furnitureDetour
        cfg.particleCount = 200
        cfg.initialHeadingBiasSigmaDeg = 0
        cfg.headingBiasWalkDegPerM = 0
        cfg.initialScaleSigma = 0
        cfg.scaleWalkPerM = 0
        cfg.positionNoiseFraction = 0
        cfg.positionNoiseFloorCm = 0
        let loc = MagneticLocalizer(field: field, walkable: map, config: cfg, seed: 7)
        loc.reset(start: start, spreadCm: 40)
        return loc
    }

    /// 走廊里沿 +x 走到门洞前 1.5 m 就左转（-y）：没有找门洞时发布点顶在墙下不动，打开后挪到门前并穿门进房间，全程不穿墙。
    func testTurnIntoWallSeeksNearbyDoor() {
        let map = geometry()
        var reached: [Bool: Point2] = [:]
        for seek in [false, true] {
            let start = Point2(500, 600)
            let loc = localizer(map, at: start, doorSeek: seek)
            var last = start
            for _ in 0..<1 {
                let e = loc.step(delta: Point2(50, 0), feature: nil)
                XCTAssertTrue(map.wallMotionIsClear(from: last, to: e.position))
                last = e.position
            }
            for _ in 0..<8 {
                let e = loc.step(delta: Point2(0, -40), feature: nil)
                XCTAssertTrue(map.wallMotionIsClear(from: last, to: e.position), "\(last) -> \(e.position)")
                last = e.position
            }
            reached[seek] = last
        }
        XCTAssertGreaterThan(reached[false]!.y, 480)   // 原来：顶在墙下
        XCTAssertLessThan(reached[true]!.y, 450)       // 找到门洞，进了房间
        XCTAssertGreaterThan(reached[true]!.x, 690)
    }

    /// 门在 2.5 m 以外：不猜，照旧顶墙（交给其它恢复手段）。
    func testDoorBeyondRadiusIsNotGuessed() {
        let map = geometry()
        let start = Point2(200, 600)
        let loc = localizer(map, at: start, doorSeek: true)
        var last = start
        for _ in 0..<8 {
            let e = loc.step(delta: Point2(0, -40), feature: nil)
            XCTAssertTrue(map.wallMotionIsClear(from: last, to: e.position))
            last = e.position
        }
        XCTAssertGreaterThan(last.y, 480)
        XCTAssertLessThan(last.x, 450)
    }

    /// 房间里一张桌子（x 500–700, y 300–500）挡在路中间：沿 +x 走迎面顶到桌子。
    /// 关掉时发布点停在桌前；打开后沿桌边绕到粒子多的一侧，继续往前走，全程不穿桌子。
    func testHeadOnFurnitureIsDetoured() throws {
        let data = Data("""
            {"width":1200,"height":900,"floorPolygons":[[0,0,1200,0,1200,900,0,900]],
             "units":[{"id":"R","category":"room","polygon":[0,0,1200,0,1200,900,0,900]}],
             "mapElementList":[
               {"shapeType":"MapShelf","code":"Room-table-1","x":500,"y":300,"width":200,"height":200,"rotation":0,"heightCm":75}]}
            """.utf8)
        let map = try XCTUnwrap(WalkableMap(roomsOf: try StoreDataLoader.loadMap(data)))
        var reached: [Bool: Point2] = [:]
        for detour in [false, true] {
            let start = Point2(250, 340)
            let loc = localizer(map, at: start, doorSeek: true, furnitureDetour: detour)
            var last = start
            for _ in 0..<12 {
                let e = loc.step(delta: Point2(40, 0), feature: nil)
                // 不进桌子本体（放宽的 15 cm 边可以擦过）
                XCTAssertFalse((500...700).contains(e.position.x) && (300...500).contains(e.position.y), "\(e.position)")
                last = e.position
            }
            reached[detour] = last
        }
        XCTAssertLessThan(reached[false]!.x, 500)      // 原来：停在桌前
        XCTAssertGreaterThan(reached[true]!.x, 520)    // 绕过桌边继续往前
    }
}
