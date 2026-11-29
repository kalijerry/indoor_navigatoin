import Dispatch
import Foundation
import XCTest
@testable import HPASSKit

/// Fixed synthetic shelf plan. These checks measure segment validity, not localization error.
final class GridGeometryReplayTests: XCTestCase {
    private let width = 1_500, height = 900
    private var shelves: [ShelfRect] {
        (0..<6).map { i in
            ShelfRect(code: "s\(i)", x: Double(200 + 200 * i), y: i.isMultiple(of: 2) ? 350 : 550,
                      width: 50, height: 400, rotation: 0)
        }
    }

    private func makeMap() -> WalkableMap {
        let w = Double(width), h = Double(height)
        return WalkableMap(floor: [[.zero, Point2(w, 0), Point2(w, h), Point2(0, h)]],
                           obstacles: shelves, widthCm: w, heightCm: h, cellCm: 25, marginCm: 0)
    }

    // Independent slab/segment intersection against the shelf rectangles in centimetres.
    // All shelf edges coincide with grid lines. Endpoints sit strictly inside cells.
    private func hits(_ s: ShelfRect, from a: Point2, to b: Point2) -> Bool {
        var enter = 0.0, leave = 1.0
        func clip(_ origin: Double, _ delta: Double, _ minValue: Double, _ maxValue: Double) -> Bool {
            if delta == 0 { return origin >= minValue && origin <= maxValue }
            let t1 = (minValue - origin) / delta, t2 = (maxValue - origin) / delta
            enter = max(enter, min(t1, t2))
            leave = min(leave, max(t1, t2))
            return enter <= leave
        }
        return clip(a.x, b.x - a.x, s.x - s.width / 2, s.x + s.width / 2)
            && clip(a.y, b.y - a.y, s.y - s.height / 2, s.y + s.height / 2)
    }

    // Half-cell sampler from main at 182ebd6. Replay both implementations on identical inputs.
    private func sampledClear(_ map: WalkableMap, from a: Point2, to b: Point2) -> Bool {
        let count = max(Int(a.distance(to: b) / (map.cellCm * 0.5)), 1)
        for i in 1...count {
            if !map.isWalkable(a + (b - a) * (Double(i) / Double(count))) { return false }
        }
        return true
    }

    // The base-revision timing build has no route-specific grid traversal API.
    #if !HPASS_GEOMETRY_BASELINE
    func testSegmentReplayAgainstShelfIntersections() {
        let map = makeMap(), obstacles = shelves
        var state: UInt64 = 20261129
        func draw(_ range: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 32) % UInt64(range))
        }
        func point() -> Point2 { Point2(Double(draw(width)) + 0.5, Double(draw(height)) + 0.5) }

        for shortMotion in [true, false] {
            let timeProbes = ProcessInfo.processInfo.environment["HPASS_GEOMETRY_TIMING"] == "1"
            var segments: [(Point2, Point2)] = []
            var probes = 0, blocked = 0, missedBySampler = 0, missed = 0, extraBlocks = 0
            while probes < 12_000 {
                let a = point()
                let b = shortMotion ? a + Point2(Double(draw(151) - 75), Double(draw(151) - 75)) : point()
                guard map.isWalkable(a), map.isWalkable(b) else { continue }
                probes += 1
                if timeProbes { segments.append((a, b)) }
                let obstructed = obstacles.contains { hits($0, from: a, to: b) }
                let clear = map.isRouteSegmentClear(from: a, to: b)
                if obstructed {
                    blocked += 1
                    if sampledClear(map, from: a, to: b) { missedBySampler += 1 }
                    if clear { missed += 1 }
                } else if !clear { extraBlocks += 1 }
            }
            let workload = shortMotion ? "short motion" : "long sightline"
            print("\(workload): \(probes) open-endpoint segments; \(blocked) obstructed; "
                  + "false clears legacy=\(missedBySampler), current=\(missed); current false blocks=\(extraBlocks)")
            XCTAssertGreaterThan(missedBySampler, 0)
            XCTAssertEqual(missed, 0, workload)
            XCTAssertEqual(extraBlocks, 0, workload)
            if timeProbes {
                func time(_ label: String, _ clear: (Point2, Point2) -> Bool) {
                    let before = DispatchTime.now().uptimeNanoseconds
                    var accepted = 0
                    for (a, b) in segments where clear(a, b) { accepted += 1 }
                    let elapsed = DispatchTime.now().uptimeNanoseconds - before
                    print("\(workload) \(label): \(accepted) clear, \(Double(elapsed) / 1e6) ms")
                }
                time("legacy") { a, b in sampledClear(map, from: a, to: b) }
                time("current", map.isRouteSegmentClear(from:to:))
            }
        }
    }

    #endif

    /// For timings on the same host, run on both revisions, with this file present on each:
    /// HPASS_GEOMETRY_TIMING=1 swift test -c release --filter GridGeometryReplayTests
    func testRouteTiming() throws {
        guard ProcessInfo.processInfo.environment["HPASS_GEOMETRY_TIMING"] == "1" else {
            throw XCTSkip("Enable HPASS_GEOMETRY_TIMING for the release-mode route benchmark")
        }
        let router = GridRouter(walkable: makeMap())
        for (kind, y) in [("direct", 75.0), ("detour", 450.0)] {
            let start = Point2(25, y), end = Point2(1475, y)
            let path = try XCTUnwrap(router.path(from: start, to: end))
            let repeats = 100
            var count = 0
            let before = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<repeats { count += router.path(from: start, to: end)?.count ?? 0 }
            let elapsed = DispatchTime.now().uptimeNanoseconds - before
            XCTAssertEqual(count, path.count * repeats)
            print("GridRouter \(kind): \(repeats) routes, \(path.count) vertices, \(Double(elapsed) / 1e6) ms")
        }
    }
}
