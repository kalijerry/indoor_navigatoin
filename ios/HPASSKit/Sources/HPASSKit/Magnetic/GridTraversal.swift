/// Traverses a half-open raster in segment order, without constructing a list of cells.
enum GridTraversal {
    /// Coordinates on a grid line belong to its right/bottom cell, including the endpoints.
    /// At an interior corner, occupancy checks also require the two side cells to be clear.
    /// Room transitions can omit these point contacts to see only the path actually travelled.
    static func allCells(from a: Point2, to b: Point2, cellCm: Double, cols: Int, rows: Int,
                         includeCornerSides: Bool = true, includingEndpointCorners: Bool = false,
                         visit: (Int) -> Bool) -> Bool {
        let x0 = a.x / cellCm, y0 = a.y / cellCm
        let x1 = b.x / cellCm, y1 = b.y / cellCm
        // Check the fractional indices before converting. This also rejects NaN and infinity.
        guard x0 >= 0, x0 < Double(cols), y0 >= 0, y0 < Double(rows),
              x1 >= 0, x1 < Double(cols), y1 >= 0, y1 < Double(rows) else { return false }

        var x = Int(x0), y = Int(y0)
        let endX = Int(x1), endY = Int(y1)
        guard visit(y * cols + x) else { return false }
        if x == endX && y == endY { return true }

        let stepX = endX > x ? 1 : -1, stepY = endY > y ? 1 : -1
        // Both travel directions compare crossing times from the same endpoint. Recompute
        // from integer boundaries so accumulated floating-point increments cannot break ties.
        // Compare in the map's original coordinates: dividing each endpoint by e.g. a
        // 25 cm cell first can turn an exact corner crossing into two unequal products.
        let forward = a.x < b.x
        let reference = forward ? a : b
        let dx = abs(b.x - a.x), dy = abs(b.y - a.y)
        while x != endX || y != endY {
            if x == endX {
                y += stepY
            } else if y == endY {
                x += stepX
            } else {
                let edgeX = Double(stepX > 0 ? x + 1 : x) * cellCm
                let edgeY = Double(stepY > 0 ? y + 1 : y) * cellCm
                // Compare distances divided by dx/dy by cross-multiplying instead.
                let tx = abs(edgeX - reference.x) * dy, ty = abs(edgeY - reference.y) * dx
                if tx == ty {
                    let endpoint = (edgeX == a.x && edgeY == a.y) || (edgeX == b.x && edgeY == b.y)
                    if includeCornerSides && (includingEndpointCorners || !endpoint) {
                        guard visit(y * cols + x + stepX), visit((y + stepY) * cols + x) else { return false }
                    }
                    x += stepX
                    y += stepY
                } else if forward ? tx < ty : tx > ty {
                    x += stepX
                } else {
                    y += stepY
                }
            }
            guard visit(y * cols + x) else { return false }
        }
        return true
    }
}
