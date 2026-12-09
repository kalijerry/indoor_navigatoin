import Foundation

/// 可走栅格上的 A*：通道图缺失（房间扫描）或不连通时的兜底。
///
/// 8 邻域，不允许斜着擦过不可走格的角；找到的格子路径再做“拉直”
/// （从当前点尽量远地直连到看得见的下一点），最后得到很少的折点。
///
/// 离墙 / 家具的余量（2026-12-09，实测路线贴着墙角、门框和家具边走）：先算每格到最近不可走格的距离，
/// A* 每一步的代价按离障碍物多近加罚（`desiredClearanceCm` 以内越近罚越多），路线自然走通道、门洞的中间；
/// 拉直时也不许比 A* 原路更贴近障碍物，不然一拉直又贴回墙角。
public struct GridRouter {
    public let walkable: WalkableMap
    /// 起点 / 终点不在可走格上时，最多向外找多远（cm）
    public var snapRadiusCm: Double = 400
    /// 希望离墙 / 家具至少这么远（cm）。比这近的格子走起来更贵；0 = 关掉余量，纯最短路
    public var desiredClearanceCm: Double = 90
    /// 贴着障碍物走一格的额外代价（相对格长）。2 = 贴墙走一格算三格
    public var clearanceWeight: Double = 2

    /// 每格到最近不可走格（或地图边）的距离（cm）；不可走格为 0
    let clearance: [Float]

    public init(walkable: WalkableMap) {
        self.walkable = walkable
        clearance = Self.distanceField(walkable)
    }

    /// 两遍倒角距离变换（正交 1、对角 √2，单位格），再乘格长。
    static func distanceField(_ w: WalkableMap) -> [Float] {
        let cols = w.cols, rows = w.rows
        let inf = Float.greatestFiniteMagnitude / 4
        var d = [Float](repeating: inf, count: cols * rows)
        for k in 0..<(cols * rows) where !w.isWalkable(index: k) { d[k] = 0 }
        let diag = Float(2.0.squareRoot())
        // 地图边当障碍物：边上的格子离边 0.5 格
        func at(_ i: Int, _ j: Int) -> Float { (i < 0 || j < 0 || i >= cols || j >= rows) ? -0.5 : d[j * cols + i] }
        for j in 0..<rows {
            for i in 0..<cols {
                let k = j * cols + i
                guard d[k] > 0 else { continue }
                d[k] = min(d[k], at(i - 1, j) + 1, at(i, j - 1) + 1, at(i - 1, j - 1) + diag, at(i + 1, j - 1) + diag)
            }
        }
        for j in stride(from: rows - 1, through: 0, by: -1) {
            for i in stride(from: cols - 1, through: 0, by: -1) {
                let k = j * cols + i
                guard d[k] > 0 else { continue }
                d[k] = min(d[k], at(i + 1, j) + 1, at(i, j + 1) + 1, at(i + 1, j + 1) + diag, at(i - 1, j + 1) + diag)
            }
        }
        let cell = Float(w.cellCm)
        return d.map { $0 * cell }
    }

    /// 点所在格离障碍物的距离（cm）；地图外为 0
    func clearance(at p: Point2) -> Double {
        let cell = walkable.cellCm
        let i = Int((p.x / cell).rounded(.down)), j = Int((p.y / cell).rounded(.down))
        guard i >= 0, j >= 0, i < walkable.cols, j < walkable.rows else { return 0 }
        return Double(clearance[j * walkable.cols + i])
    }

    /// 线段上（每半格采样）离障碍物最近的距离（cm）
    func minClearance(from a: Point2, to b: Point2) -> Double {
        let n = max(Int(a.distance(to: b) / (walkable.cellCm * 0.5)), 1)
        var m = Double.infinity
        for s in 0...n {
            let t = Double(s) / Double(n)
            m = min(m, clearance(at: a + (b - a) * t))
        }
        return m
    }

    /// 走进离障碍物 c（cm）的格子，每 cm 的代价倍数
    private func stepFactor(_ c: Float) -> Double {
        guard desiredClearanceCm > 0, clearanceWeight > 0 else { return 1 }
        let short = max(0, desiredClearanceCm - Double(c)) / desiredClearanceCm
        return 1 + clearanceWeight * short * short
    }

    /// 拉直 a → b 时最低要留的余量：不比原路贴近（原路本身就窄的地方，比如门洞，按原路），也不要求超过期望余量。
    /// 留半格容差：采样点落在格子边上会差一格。
    private func shortcutOK(_ a: Point2, _ b: Point2, needCm: Double) -> Bool {
        guard isSegmentClear(from: a, to: b) else { return false }
        guard desiredClearanceCm > 0 else { return true }
        return minClearance(from: a, to: b) >= min(needCm, desiredClearanceCm) - walkable.cellCm * 0.5
    }

    private struct Entry { var f: Double; var g: Double; var k: Int }

    /// IMDF 的相邻单元可以都标成可走，仍然只能通过连接这两个单元的门。
    func isSegmentClear(from a: Point2, to b: Point2) -> Bool {
        walkable.isRouteSegmentClear(from: a, to: b)
            && !(walkable.rooms?.routeCrossesWithoutDoor(from: a, to: b) ?? false)
    }

    /// 返回拉直后的折线（起点、终点都已吸附到可走格）；不可达返回 nil。
    public func path(from a: Point2, to b: Point2) -> [Point2]? {
        guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { return nil }
        guard let s = walkable.nearestWalkable(to: a, radiusCm: snapRadiusCm),
              let g = walkable.nearestWalkable(to: b, radiusCm: snapRadiusCm) else { return nil }
        // 直达（且不比两端更贴近障碍物）就是最好的路；开放区域无需分配整张图的 A* 工作数组。
        if shortcutOK(s, g, needCm: min(clearance(at: s), clearance(at: g))) { return [s, g] }
        let cols = walkable.cols, rows = walkable.rows, cell = walkable.cellCm
        func idx(_ p: Point2) -> Int {
            min(max(Int(p.x / cell), 0), cols - 1) + min(max(Int(p.y / cell), 0), rows - 1) * cols
        }
        func center(_ k: Int) -> Point2 { Point2((Double(k % cols) + 0.5) * cell, (Double(k / cols) + 0.5) * cell) }
        let sk = idx(s), gk = idx(g)

        let gi = gk % cols, gj = gk / cols
        func h(_ k: Int) -> Double {
            let dx = Double(abs(k % cols - gi)), dy = Double(abs(k / cols - gj))
            return (dx + dy + (2.0.squareRoot() - 2) * min(dx, dy)) * cell
        }
        var best = [Double](repeating: .infinity, count: cols * rows)
        var prev = [Int32](repeating: -1, count: cols * rows)
        var heap = RouteBinaryHeap<Entry> { l, r in l.f != r.f ? l.f < r.f : l.k < r.k }
        best[sk] = 0
        heap.push(Entry(f: h(sk), g: 0, k: sk))
        let diag = 2.0.squareRoot() * cell
        var found = false
        while let e = heap.pop() {
            if e.g > best[e.k] { continue }
            if e.k == gk { found = true; break }
            let ci = e.k % cols, cj = e.k / cols
            for dj in -1...1 {
                for di in -1...1 where di != 0 || dj != 0 {
                    let ni = ci + di, nj = cj + dj
                    guard ni >= 0, ni < cols, nj >= 0, nj < rows else { continue }
                    let nk = nj * cols + ni
                    guard walkable.isWalkable(index: nk) else { continue }
                    if di != 0 && dj != 0 {
                        guard walkable.isWalkable(index: cj * cols + ni),
                              walkable.isWalkable(index: nj * cols + ci) else { continue }
                    }
                    let ng = e.g + (di != 0 && dj != 0 ? diag : cell) * stepFactor(clearance[nk])
                    if ng < best[nk] - 1e-9 {
                        if let rooms = walkable.rooms, rooms.routeCrossesWithoutDoor(from: center(e.k), to: center(nk)) {
                            continue
                        }
                        best[nk] = ng
                        prev[nk] = Int32(e.k)
                        heap.push(Entry(f: ng + h(nk), g: ng, k: nk))
                    }
                }
            }
        }
        guard found else { return nil }
        // 保留首尾格心。吸附点若偏在格子一角，到相邻格心的线段可能和 A* 验过的中心线不同。
        var pts = [g]
        var k = gk
        while k != sk {
            pts.append(center(k))
            k = Int(prev[k])
        }
        pts.append(center(sk))
        pts.append(s)
        pts.reverse()

        // 拉直：从当前点尽量远地直连，但这一段不能比 A* 原路（i…j 之间）更贴近障碍物
        let clr = pts.map { clearance(at: $0) }
        var out: [Point2] = [pts[0]]
        var i = 0
        while i < pts.count - 1 {
            var j = pts.count - 1
            while j > i + 1 {
                let need = clr[i...j].min() ?? 0
                if shortcutOK(pts[i], pts[j], needCm: need) { break }
                j -= 1
            }
            guard j > i, isSegmentClear(from: pts[i], to: pts[j]) else { return nil }
            out.append(pts[j])
            i = j
        }
        return out
    }
}
