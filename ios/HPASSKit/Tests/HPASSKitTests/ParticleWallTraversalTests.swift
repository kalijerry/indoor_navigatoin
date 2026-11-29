import XCTest
@testable import HPASSKit

final class ParticleWallTraversalTests: XCTestCase {
    // Two walkable regions separated by a 25 cm wide, floor-to-ceiling strip.
    private let left = [Point2(0, 0), Point2(125, 0), Point2(125, 400), Point2(0, 400)]
    private let right = [Point2(150, 0), Point2(400, 0), Point2(400, 400), Point2(150, 400)]

    private var regions: RoomGraph {
        RoomGraph(units: [MapUnit(id: "L", polygon: left), MapUnit(id: "R", polygon: right)],
                  doors: [], walls: [], obstacles: [], widthCm: 400, heightCm: 400)
    }

    private var field: MagneticFieldMap {
        let f = MagneticFeature(total: 49, vertical: 40, horizontal: 28)
        return MagneticFieldMap(widthCm: 400, heightCm: 400, cellCm: 200,
                                cells: [f, nil, nil, nil], sigmas: [f, nil, nil, nil])
    }

    func testColdStartDoesNotSeedParticlesInsideAnObstacleInAMappedCell() {
        let r = regions
        let loc = MagneticLocalizer(field: field, walkable: WalkableMap(rooms: r), seed: 38)
        XCTAssertEqual(loc.roomMasses(in: r).reduce(0, +), 1, accuracy: 1e-9)
    }

    func testInvalidStartIsProjectedOrTreatedAsAnUnknownStart() throws {
        let r = regions, w = WalkableMap(rooms: r)
        var c = MagneticConfig()
        c.localRecovery = true
        let loc = MagneticLocalizer(field: field, walkable: w, config: c, seed: 38)
        let gap = Point2(135, 200)
        let projected = try XCTUnwrap(w.nearestWalkable(to: gap, radiusCm: 300))
        loc.reset(start: gap, spreadCm: 0)
        XCTAssertTrue(loc.isConverged)
        XCTAssertEqual(loc.estimate().position.x, projected.x, accuracy: 1e-8)
        loc.declareLost(local: true)
        XCTAssertEqual(loc.localRecoveryCenter, projected)

        loc.reset(start: Point2(5_000, 200), spreadCm: 0)
        XCTAssertFalse(loc.startedFromPrior)
        XCTAssertFalse(loc.isConverged)
        XCTAssertNil(loc.localRecoveryCenter)
        XCTAssertEqual(loc.roomMasses(in: r).reduce(0, +), 1, accuracy: 1e-9)
    }

    func testUnsnappableExternalSampleKeepsWalkableHypotheses() {
        let r = regions
        let loc = MagneticLocalizer(field: field, walkable: WalkableMap(rooms: r), seed: 38)
        loc.applyRegion(distance: { _ in 0 }, sample: { Point2(5_000, 200) })
        XCTAssertEqual(loc.roomMasses(in: r).reduce(0, +), 1, accuracy: 1e-9)
    }

    func testACompletelyDisjointGeometryRestartsTheSearchOnTheNewFloor() {
        let loc = MagneticLocalizer(field: field, walkable: WalkableMap(rooms: regions), seed: 38)
        loc.reset(start: Point2(25, 200), spreadCm: 0)
        let polygon = [Point2(350, 0), Point2(400, 0), Point2(400, 400), Point2(350, 400)]
        let r = RoomGraph(units: [MapUnit(id: "new", polygon: polygon)],
                          doors: [], walls: [], obstacles: [], widthCm: 400, heightCm: 400)
        loc.replaceGeometry(walkable: WalkableMap(rooms: r), raycaster: nil)
        XCTAssertFalse(loc.isConverged)
        XCTAssertEqual(loc.roomMasses(in: r)[0], 1, accuracy: 1e-9)
    }

    func testInvalidatedDominantModeCannotOutweighASurvivingParticle() {
        let loc = MagneticLocalizer(field: field, walkable: WalkableMap(rooms: regions), seed: 46)
        let old = Point2(25, 200)
        loc.reset(start: old, spreadCm: 0)
        loc.moveParticlesForTesting(fraction: 0.1, to: Point2(375, 200), spreadCm: 0)
        loc.applyPositionPrior(old, sigmaCm: 1, weight: 1)
        let polygon = [Point2(350, 0), Point2(400, 0), Point2(400, 400), Point2(350, 400)]
        let r = RoomGraph(units: [MapUnit(id: "remaining", polygon: polygon)],
                          doors: [], walls: [], obstacles: [], widthCm: 400, heightCm: 400)
        loc.replaceGeometry(walkable: WalkableMap(rooms: r), raycaster: nil)
        XCTAssertFalse(loc.isConverged)
        XCTAssertEqual(loc.roomMasses(in: r)[0], 1, accuracy: 1e-9)
        XCTAssertEqual(loc.particleMean.x, 375, accuracy: 1e-8)
    }

    func testTwoParticleStepsCannotSlipThroughADiagonalContact() {
        let first = [Point2(0, 0), Point2(25, 0), Point2(25, 25), Point2(0, 25)]
        let second = first.map { $0 + Point2(25, 25) }
        let w = WalkableMap(floor: [first, second], obstacles: [], widthCm: 400, heightCm: 400)
        var c = MagneticConfig()
        c.initialHeadingBiasSigmaDeg = 0
        c.headingBiasWalkDegPerM = 0
        c.initialScaleSigma = 0
        c.scaleWalkPerM = 0
        c.positionNoiseFraction = 0
        c.positionNoiseFloorCm = 0
        let loc = MagneticLocalizer(field: field, walkable: w, config: c, seed: 46)
        let start = Point2(12.5, 12.5)
        loc.reset(start: start, spreadCm: 0)
        for _ in 0..<2 { loc.step(delta: Point2(12.5, 12.5), feature: nil) }
        XCTAssertEqual(loc.particleMean.x, start.x, accuracy: 1e-8)
        XCTAssertEqual(loc.particleMean.y, start.y, accuracy: 1e-8)
    }

    func testResamplingRougheningCannotJumpOverAnObstacleToAWalkableEndpoint() {
        let r = regions
        let origin = Point2(110, 200)
        var c = MagneticConfig()
        c.particleCount = 500
        c.roomConstraints = false
        c.randomInjectionConverged = 0
        c.resampleThreshold = 0.75
        c.roughenCm = 70
        let loc = MagneticLocalizer(field: field, walkable: WalkableMap(rooms: r), config: c, seed: 38)
        loc.reset(start: origin, spreadCm: 0)
        loc.moveParticlesForTesting(fraction: 0.5, to: Point2(25, 200), spreadCm: 0)
        loc.applyRobustPositionPrior(origin, sigmaCm: 1, weight: 10)
        XCTAssertLessThan(loc.estimate().effectiveRatio, c.resampleThreshold)
        XCTAssertEqual(loc.roomMasses(in: r)[0], 1, accuracy: 1e-9)
    }

    func testStationaryContractionPreservesHypothesesBehindAnObstacle() {
        // The localizer gets occupancy only. The labels below measure each side independently.
        let w = WalkableMap(floor: [left, right], obstacles: [], widthCm: 400, heightCm: 400)
        var c = MagneticConfig()
        c.particleCount = 400
        c.stationaryFreeze = true
        c.stationaryFreezeSpreadCm = 2
        c.clusterRadiusCm = 400
        let loc = MagneticLocalizer(field: field, walkable: w, config: c, seed: 38)
        let r = regions
        loc.reset(start: Point2(50, 200), spreadCm: 0)
        loc.moveParticlesForTesting(fraction: 0.25, to: Point2(250, 200), spreadCm: 0)
        XCTAssertTrue(loc.freezeStationary())
        XCTAssertEqual(loc.roomMasses(in: r)[1], 0.25, accuracy: 1e-9)
        loc.releaseStationaryFreeze()
        XCTAssertEqual(loc.roomMasses(in: r)[1], 0.25, accuracy: 1e-9)
    }
}
