import XCTest
@testable import HPASSKit

final class WallMotionTests: XCTestCase {
    private let center = Point2(750, 400)
    private let tangent = Point2(0.8, 0.6)
    private let normal = Point2(-0.6, 0.8)
    private var angle: Double { atan2(tangent.y, tangent.x) * 180 / .pi }
    private let floor = [Point2(0, 0), Point2(1500, 0), Point2(1500, 800), Point2(0, 800)]

    private func motion(wall: MapRect? = nil, furniture: [ShelfRect] = []) -> WalkableMap {
        WalkableMap(units: [MapUnit(id: "R1", category: "room", polygon: floor)], doors: [],
                    walls: wall.map { [$0] } ?? [], obstacles: furniture, widthCm: 1500, heightCm: 800)
    }

    private func localizer(_ walk: WalkableMap, at start: Point2, enabled: Bool = true) -> MagneticLocalizer {
        let f = MagneticFeature(total: 48, vertical: -32, horizontal: 36)
        let sigma = MagneticFeature(total: 2, vertical: 2, horizontal: 2)
        let field = MagneticFieldMap(widthCm: 1500, heightCm: 800, cellCm: 50,
            cells: Array(repeating: f, count: 480), sigmas: Array(repeating: sigma, count: 480))
        var c = MagneticConfig()
        c.wallTangentMotion = enabled
        c.wallStallRecovery = enabled
        c.sustainedClusterEvidence = true
        c.roomConstraints = true
        c.initialHeadingBiasSigmaDeg = 0
        c.headingBiasWalkDegPerM = 0
        c.initialScaleSigma = 0
        c.scaleWalkPerM = 0
        c.positionNoiseFraction = 0
        c.positionNoiseFloorCm = 0
        let l = MagneticLocalizer(field: field, walkable: walk, config: c, seed: 5)
        l.reset(start: start, spreadCm: 0)
        return l
    }

    private func checkGlancingMotion(_ walk: WalkableMap, start: Point2, file: StaticString = #filePath, line: UInt = #line) {
        // Intended walk is parallel, but the reported starting location is 50 cm wallward
        // and the remaining heading error brings the raw PDR proposal into the obstacle.
        let drifted = tangent * 62 - normal * 29
        let intendedStart = start + normal * 50
        XCTAssertTrue(walk.wallMotionIsClear(from: intendedStart, to: intendedStart + drifted), file: file, line: line)
        XCTAssertFalse(walk.wallMotionIsClear(from: start, to: start + drifted), file: file, line: line)
        let off = localizer(walk, at: start, enabled: false)
        XCTAssertLessThan(off.step(delta: drifted, feature: nil).position.distance(to: start), 1e-7, file: file, line: line)

        let on = localizer(walk, at: start)
        var previous = start
        for _ in 0..<5 {
            let e = on.step(delta: drifted, feature: nil)
            XCTAssertTrue(e.converged && e.wallMotionConstrained, file: file, line: line)
            XCTAssertGreaterThan((e.position - previous).dot(tangent), 55, file: file, line: line)
            XCTAssertTrue(walk.wallMotionIsClear(from: previous, to: e.position), file: file, line: line)
            XCTAssertGreaterThan((on.particleMean - center).dot(normal), 0, file: file, line: line)
            XCTAssertGreaterThan((e.position - center).dot(normal), 0, file: file, line: line)
            previous = e.position
        }
        XCTAssertGreaterThan(previous.distance(to: start), 250, file: file, line: line)
    }

    func testRotatedWallTracksParallelWithHalfMeterOffset() {
        let walk = motion(wall: MapRect(center: center, width: 1000, thickness: 10, rotationDeg: angle))
        checkGlancingMotion(walk, start: center - tangent * 250 + normal * 44)
    }

    func testHeadOnDoesNotSlideOrTunnelAndStopsReportingTracking() {
        let walk = motion(wall: MapRect(center: center, width: 1150, thickness: 10, rotationDeg: 0))
        let start = Point2(725, 440)
        let l = localizer(walk, at: start)
        for _ in 0..<2 {
            let e = l.step(delta: Point2(0, -60), feature: nil)
            XCTAssertTrue(e.converged)
            XCTAssertLessThan(e.position.distance(to: start), 1e-7)
        }
        let blocked = l.step(delta: Point2(0, -60), feature: nil)
        XCTAssertFalse(blocked.converged)
        XCTAssertLessThan(l.particleMean.distance(to: start), 1e-7)
        XCTAssertEqual(l.lostCount, 1)
    }

    func testTwoBlockedUpdatesOpenSameSideRetryAtRasterStaircase() {
        let walk = motion(wall: MapRect(center: center, width: 1000, thickness: 10, rotationDeg: angle))
        let start = center - tangent * 320 + normal * 22
        let drifted = tangent * 62 - normal * 29
        XCTAssertTrue(walk.isWalkable(start))
        XCTAssertFalse(walk.wallMotionIsClear(from: start, to: start + tangent * 62))
        let l = localizer(walk, at: start)
        for _ in 0..<2 {
            XCTAssertLessThan(l.step(delta: drifted, feature: nil).position.distance(to: start), 1e-7)
        }
        let retry = l.step(delta: drifted, feature: nil)
        XCTAssertTrue(retry.converged)
        XCTAssertEqual((retry.position - start).dot(tangent), 62, accuracy: 1e-7)
        XCTAssertGreaterThanOrEqual((retry.position - start).dot(normal), 49.99)
        XCTAssertTrue(walk.wallMotionIsClear(from: start, to: retry.position))
    }

    func testRotatedFurnitureEdgeSlidesButFurnitureStaysHard() {
        let furniture = ShelfRect(code: "fixture", x: center.x, y: center.y, width: 1000, height: 80, rotation: angle)
        let walk = motion(furniture: [furniture])
        checkGlancingMotion(walk, start: center - tangent * 250 + normal * 74)
        XCTAssertFalse(walk.wallMotionIsClear(from: center + normal * 95, to: center - normal * 95))
    }

    func testRealDoorRemainsTraversableButWallDoesNot() {
        let wall = MapRect(center: center, width: 1400, thickness: 10, rotationDeg: 0)
        let door = MapRect(center: center, width: 100, thickness: 12, rotationDeg: 0)
        let units = [
            MapUnit(id: "R1", category: "room", polygon: [floor[0], floor[1], Point2(1500, 400), Point2(0, 400)]),
            MapUnit(id: "R2", category: "room", polygon: [Point2(0, 400), Point2(1500, 400), floor[2], floor[3]])
        ]
        let w = WalkableMap(units: units, doors: [door], walls: [wall], obstacles: [], widthCm: 1500, heightCm: 800)
        XCTAssertTrue(w.wallMotionIsClear(from: Point2(750, 455), to: Point2(750, 345)))
        XCTAssertFalse(w.wallMotionIsClear(from: Point2(925, 455), to: Point2(925, 345)))
    }

    func testFlagOnlyOnSmallMapPDRProfiles() {
        XCTAssertFalse(MagneticConfig().wallTangentMotion)
        XCTAssertTrue(MagneticConfig.liveColdStart(visualOdometry: false, mapAreaM2: 250).wallTangentMotion)
        XCTAssertTrue(MagneticConfig.tracking(odometry: .pdr, mapAreaM2: 250).wallTangentMotion)
        XCTAssertFalse(MagneticConfig.liveColdStart(visualOdometry: true, mapAreaM2: 250).wallTangentMotion)
        XCTAssertFalse(MagneticConfig.tracking(odometry: .vio, mapAreaM2: 250).wallTangentMotion)
        XCTAssertFalse(MagneticConfig.liveColdStart(visualOdometry: false, mapAreaM2: 4000).wallTangentMotion)
    }
}
