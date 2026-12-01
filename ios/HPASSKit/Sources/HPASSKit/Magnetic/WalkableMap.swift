import Foundation

/// 把通道中心线（`MapCross`，带宽度）栅格化成「能走的地方」，并记录每格的通道走向。
///
/// 定位用它做两件事：
/// 1. 粒子不能穿货架：新位置不在通道里、或一步走过去中途穿过货架，就扣分；
/// 2. 通道走向先验：在单一走向的通道里，行走方向应该沿通道轴线（场地货架几乎全是 0°/90°）。
///    路口、岔口的格子有多个走向，不施加走向约束。
public struct WalkableMap {
    public let widthCm: Double
    public let heightCm: Double
    public let cellCm: Double
    public let cols: Int
    public let rows: Int

    /// 每格的状态：0 不可走；1 可走，走向未定（路口）；2 可走，走向见 `axis`。
    private var state: [UInt8]
    /// 通道走向，弧度，范围 [0, π)。只在 state == 2 时有意义。
    private var axis: [Float]
    private var walkableIndices: [Int] = []
    /// 房间约束（办公室地图：单元 + 门 + 墙建出来的）。通道地图、普通房间地面为 nil
    public private(set) var rooms: RoomGraph?
    var wallMotionFaces: WallMotionFaces?

    /// - Parameters:
    ///   - marginCm: 在通道宽度之外再放宽多少，容忍地图中心线与真实通道的偏差。
    public init(crosses: [CrossSegment], widthCm: Double, heightCm: Double,
                cellCm: Double = 25, marginCm: Double = 20) {
        precondition(widthCm > 0 && heightCm > 0 && cellCm > 0)
        self.widthCm = widthCm
        self.heightCm = heightCm
        self.cellCm = cellCm
        cols = Int((widthCm / cellCm).rounded(.up))
        rows = Int((heightCm / cellCm).rounded(.up))
        state = [UInt8](repeating: 0, count: cols * rows)
        axis = [Float](repeating: 0, count: cols * rows)

        for c in crosses {
            let dx = c.b.x - c.a.x, dy = c.b.y - c.a.y
            let len2 = dx * dx + dy * dy
            guard len2 > 1e-6 else { continue }
            var ang = atan2(dy, dx)
            if ang < 0 { ang += Double.pi }
            if ang >= Double.pi { ang -= Double.pi }
            let half = max(c.lineWidth, 0) / 2 + marginCm
            let minX = min(c.a.x, c.b.x) - half, maxX = max(c.a.x, c.b.x) + half
            let minY = min(c.a.y, c.b.y) - half, maxY = max(c.a.y, c.b.y) + half
            let i0 = max(Int(minX / cellCm), 0), i1 = min(Int(maxX / cellCm), cols - 1)
            let j0 = max(Int(minY / cellCm), 0), j1 = min(Int(maxY / cellCm), rows - 1)
            guard i0 <= i1, j0 <= j1 else { continue }
            for j in j0...j1 {
                for i in i0...i1 {
                    let px = (Double(i) + 0.5) * cellCm, py = (Double(j) + 0.5) * cellCm
                    let t = min(max(((px - c.a.x) * dx + (py - c.a.y) * dy) / len2, 0), 1)
                    let qx = c.a.x + t * dx, qy = c.a.y + t * dy
                    guard hypot(px - qx, py - qy) <= half else { continue }
                    let k = j * cols + i
                    if state[k] == 0 {
                        state[k] = 2
                        axis[k] = Float(ang)
                    } else if state[k] == 2 {
                        // 与已有走向差超过 20° 就是路口
                        var d = abs(Double(axis[k]) - ang)
                        d = min(d, Double.pi - d)
                        if d > 20 * Double.pi / 180 { state[k] = 1 }
                    }
                }
            }
        }
        for k in 0..<state.count where state[k] != 0 { walkableIndices.append(k) }
    }

    /// 房间：地面多边形以内、家具（四周放宽 marginCm）以外都能走，没有通道走向。
    public init(floor: [[Point2]], obstacles: [ShelfRect], widthCm: Double, heightCm: Double,
                cellCm: Double = 25, marginCm: Double = 15) {
        precondition(widthCm > 0 && heightCm > 0 && cellCm > 0)
        self.widthCm = widthCm
        self.heightCm = heightCm
        self.cellCm = cellCm
        cols = Int((widthCm / cellCm).rounded(.up))
        rows = Int((heightCm / cellCm).rounded(.up))
        state = [UInt8](repeating: 0, count: cols * rows)
        axis = [Float](repeating: 0, count: cols * rows)
        wallMotionFaces = WallMotionFaces(floor: floor, furniture: obstacles, furnitureMargin: marginCm)
        // 每个多边形 / 家具只在自己的外包框里栅格化（地面多边形可能上千个，逐格对全部多边形测太慢）；结果与逐格测相同
        for poly in floor where poly.count >= 3 {
            guard let (i0, i1, j0, j1) = cellRange(minX: poly.map(\.x).min()!, maxX: poly.map(\.x).max()!,
                                                   minY: poly.map(\.y).min()!, maxY: poly.map(\.y).max()!) else { continue }
            for j in j0...j1 {
                for i in i0...i1 where state[j * cols + i] == 0 {
                    if pointInPolygon(Point2((Double(i) + 0.5) * cellCm, (Double(j) + 0.5) * cellCm), poly) { state[j * cols + i] = 1 }
                }
            }
        }
        for o in obstacles {
            let r = o.rotation * Double.pi / 180
            let hw = o.width / 2 + marginCm, hh = o.height / 2 + marginCm
            let ex = abs(cos(r)) * hw + abs(sin(r)) * hh, ey = abs(sin(r)) * hw + abs(cos(r)) * hh
            guard let (i0, i1, j0, j1) = cellRange(minX: o.x - ex, maxX: o.x + ex, minY: o.y - ey, maxY: o.y + ey) else { continue }
            for j in j0...j1 {
                for i in i0...i1 where state[j * cols + i] != 0 {
                    let p = Point2((Double(i) + 0.5) * cellCm, (Double(j) + 0.5) * cellCm)
                    if pointInRotatedRect(p, center: Point2(o.x, o.y), width: o.width, height: o.height,
                                          rotationDeg: o.rotation, margin: marginCm) { state[j * cols + i] = 0 }
                }
            }
        }
        for k in 0..<state.count where state[k] != 0 { walkableIndices.append(k) }
    }

    /// 办公室：单元（房间 / 走廊）多边形里能走，墙挡住，门 / 开口打通，家具挡住；带房间编号（`rooms`），没有通道走向。
    /// 规则见 `RoomGraph`。
    public init(units: [MapUnit], doors: [MapRect], walls: [MapRect], obstacles: [ShelfRect],
                obstaclePolygons: [[Point2]] = [], widthCm: Double, heightCm: Double,
                config: RoomGraph.Config = .init()) {
        self.init(rooms: RoomGraph(units: units, doors: doors, walls: walls, obstacles: obstacles,
                                   obstaclePolygons: obstaclePolygons, widthCm: widthCm, heightCm: heightCm, config: config))
    }

    /// 用建好的房间图（可走格 = 房间图里能走的格）
    public init(rooms g: RoomGraph) {
        widthCm = g.widthCm
        heightCm = g.heightCm
        cellCm = g.cellCm
        cols = g.cols
        rows = g.rows
        state = (0..<(g.cols * g.rows)).map { g.isOpen(index: $0) ? 1 : 0 }
        axis = [Float](repeating: 0, count: g.cols * g.rows)
        rooms = g
        wallMotionFaces = g.wallMotionFaces
        for k in 0..<state.count where state[k] != 0 { walkableIndices.append(k) }
    }

    /// 地图的房间约束版可走区域（单元来自 `StoreMap.roomUnits`）；地图没有单元返回 nil。
    public init?(roomsOf map: StoreMap, config: RoomGraph.Config = .init()) {
        guard let g = RoomGraph(map: map, config: config) else { return nil }
        self.init(rooms: g)
    }

    /// 格心落在 [minX, maxX] × [minY, maxY]（cm）里的格子的列、行范围（含两端，裁到地图内，稍放宽一格）；没有返回 nil
    private func cellRange(minX: Double, maxX: Double, minY: Double, maxY: Double) -> (Int, Int, Int, Int)? {
        guard minX.isFinite, maxX.isFinite, minY.isFinite, maxY.isFinite,
              maxX >= -cellCm, maxY >= -cellCm, minX <= widthCm + cellCm, minY <= heightCm + cellCm else { return nil }
        let i0 = max(Int((max(minX, 0) / cellCm).rounded(.down)) - 1, 0), i1 = min(Int((min(maxX, widthCm) / cellCm).rounded(.up)) + 1, cols - 1)
        let j0 = max(Int((max(minY, 0) / cellCm).rounded(.down)) - 1, 0), j1 = min(Int((min(maxY, heightCm) / cellCm).rounded(.up)) + 1, rows - 1)
        guard i0 <= i1, j0 <= j1 else { return nil }
        return (i0, i1, j0, j1)
    }

    /// 第 k 格能不能走（k = 行 × cols + 列）
    public func isWalkable(index k: Int) -> Bool { k >= 0 && k < state.count && state[k] != 0 }

    public var walkableCellCount: Int { walkableIndices.count }
    /// 可走面积（m²）。
    public var walkableAreaM2: Double { Double(walkableIndices.count) * cellCm * cellCm / 10_000 }

    private func index(_ p: Point2) -> Int? {
        let x = p.x / cellCm, y = p.y / cellCm
        guard p.x >= 0, x < Double(cols), p.y >= 0, y < Double(rows) else { return nil }
        return Int(y) * cols + Int(x)
    }

    public func isWalkable(_ p: Point2) -> Bool {
        guard let k = index(p) else { return false }
        return state[k] != 0
    }

    /// p 所在格的通道走向（弧度，[0, π)）。不可走、路口或在房间里（有房间编号）返回 nil：房间里不施加通道走向先验。
    public func axisAngle(at p: Point2) -> Double? {
        guard let k = index(p), state[k] == 2 else { return nil }
        if let g = rooms, g.roomIndex(at: p) != nil { return nil }
        return Double(axis[k])
    }

    /// 从 a 到 b 的直线是否一路都在可走区域里（每半格检查一次）。
    public func isSegmentClear(from a: Point2, to b: Point2) -> Bool {
        let d = a.distance(to: b)
        let n = max(Int(d / (cellCm * 0.5)), 1)
        for s in 1...n {
            let t = Double(s) / Double(n)
            if !isWalkable(Point2(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t)) { return false }
        }
        return true
    }

    /// 栅格寻路时逐格检查。遇到对角进出（包括端点）时，两侧都要满足 A* 的通行条件。
    func isRouteSegmentClear(from a: Point2, to b: Point2) -> Bool {
        GridTraversal.allCells(from: a, to: b, cellCm: cellCm, cols: cols, rows: rows) { state[$0] != 0 }
    }

    /// 可走区域内均匀随机取一点。没有可走格时返回 nil。
    func randomPoint(u1: Double, u2: Double, u3: Double) -> Point2? {
        guard !walkableIndices.isEmpty else { return nil }
        let k = walkableIndices[min(Int(u1 * Double(walkableIndices.count)), walkableIndices.count - 1)]
        let i = k % cols, j = k / cols
        return Point2((Double(i) + u2) * cellCm, (Double(j) + u3) * cellCm)
    }

    /// 离 p 最近的可走格中心，在 radiusCm 内找；找不到返回 nil。
    public func nearestWalkable(to p: Point2, radiusCm: Double) -> Point2? {
        if isWalkable(p) { return p }
        let r = Int((radiusCm / cellCm).rounded(.up))
        guard let k0 = index(Point2(min(max(p.x, 0), widthCm - 1), min(max(p.y, 0), heightCm - 1))) else { return nil }
        let i0 = k0 % cols, j0 = k0 / cols
        var best: Point2?
        var bd = radiusCm
        for dj in -r...r {
            for di in -r...r {
                let i = i0 + di, j = j0 + dj
                guard i >= 0, i < cols, j >= 0, j < rows, state[j * cols + i] != 0 else { continue }
                let c = Point2((Double(i) + 0.5) * cellCm, (Double(j) + 0.5) * cellCm)
                let d = c.distance(to: p)
                if d < bd { bd = d; best = c }
            }
        }
        return best
    }
}
