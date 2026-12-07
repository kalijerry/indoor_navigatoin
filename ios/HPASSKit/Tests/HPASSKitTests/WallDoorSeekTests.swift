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

    private func localizer(_ map: WalkableMap, at start: Point2, doorSeek: Bool) -> MagneticLocalizer {
        let field = MagneticFieldMap(widthCm: 1200, heightCm: 900, cellCm: 50,
                                     cells: Array(repeating: nil, count: 24 * 18),
                                     sigmas: Array(repeating: nil, count: 24 * 18))
        var cfg = MagneticConfig()
        cfg.wallTangentMotion = true
        cfg.wallStallRecovery = true
        cfg.roomConstraints = true
        cfg.wallDoorSeek = doorSeek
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
}
