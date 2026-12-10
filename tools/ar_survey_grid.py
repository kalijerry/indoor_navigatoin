"""Frozen 1 m office survey target grid; not a navigation/routing mask."""
import hashlib
import json
import math


def digest(obj):
    data = json.dumps(obj, sort_keys=True, separators=(",", ":"), allow_nan=False)
    return hashlib.sha256(data.encode("utf-8")).hexdigest()


def finite(x):
    if type(x) not in (int, float) or not math.isfinite(x):
        raise ValueError("non-finite or non-numeric coordinate")
    return x


def polygon(flat):
    if len(flat) < 6 or len(flat) % 2:
        raise ValueError("invalid floor polygon")
    return list(zip(map(finite, flat[::2]), map(finite, flat[1::2])))


def edges(poly):
    return zip(poly, poly[1:] + poly[:1])


def inside(p, poly):
    x, y = p
    hit = False
    for (ax, ay), (bx, by) in edges(poly):
        if (ay > y) != (by > y) and x < ax + (y - ay) * (bx - ax) / (by - ay):
            hit = not hit
    return hit


def intersects(a, b, c, d):
    def side(p, q, r):
        return (q[0]-p[0]) * (r[1]-p[1]) - (q[1]-p[1]) * (r[0]-p[0])

    if any(max(a[i], b[i]) < min(c[i], d[i]) or max(c[i], d[i]) < min(a[i], b[i])
           for i in (0, 1)):
        return False
    return side(a, b, c) * side(a, b, d) <= 0 and side(c, d, a) * side(c, d, b) <= 0


def rectangle(e):
    # StoreDataLoader: MapWall is centered, MapShelf et al. rotate about the top left.
    x, y, w, h = (finite(e[k]) for k in ("x", "y", "width", "height"))
    if min(w, h) <= 0:
        raise ValueError("invalid obstacle extent")
    ang = math.radians(finite(e.get("rotation", 0)))
    c, s = math.cos(ang), math.sin(ang)
    dx, dy = (-w / 2, -h / 2) if e["shapeType"] == "MapWall" else (0, 0)
    return [(x + c*(dx+i) - s*(dy+j), y + s*(dx+i) + c*(dy+j))
            for i, j in ((0, 0), (w, 0), (w, h), (0, h))]


class Grid:
    cell_cm = 100

    def __init__(self, root, map_id):
        self.floor = [polygon(p) for p in root["floorPolygons"]]
        self.block = [polygon(p) for p in root["obstaclePolygons"]]
        for e in root["mapElementList"]:
            if e["shapeType"] in ("MapWall", "MapShelf", "MapPillar", "MapTableFeature", "Rect"):
                self.block.append(rectangle(e))
            elif e["shapeType"] not in ("MapWindow", "MapOpening", "MapDoor"):
                raise ValueError("unsupported office map element")
        self.width, self.height = finite(root["width"]), finite(root["height"])
        self.cols, self.rows = (math.ceil(x / self.cell_cm) for x in (self.width, self.height))
        self.frame, self.version = root["frameId"], root["geometryVersion"]
        self.origin = list(map(finite, root["originOffsetCm"]))
        if (not self.floor or not isinstance(self.frame, str) or not self.frame or
                type(self.version) is not int or self.version <= 0 or len(self.origin) != 2 or
                not root["floorName"] or min(self.rows, self.cols) <= 0):
            raise ValueError("incomplete office geometry")
        self.targets = {k for k in range(self.rows * self.cols)
                        if self.walkable(self.center(k))}
        if not self.targets:
            raise ValueError("empty target mask")
        self.layout = dict(cellCm=self.cell_cm, cols=self.cols, rows=self.rows, order="row-major",
                           originOffsetCm=self.origin, floor=root["floorName"], ordinal=root["ordinal"],
                           frameID=self.frame, mapSHA256=digest(root), maskRule="office-centres-v1")
        self.key = dict(mapID=map_id, geometryVersion=self.version,
                        gridID=digest([map_id, self.version, self.layout, sorted(self.targets)]))

    def center(self, k):
        return ((k % self.cols + .5) * self.cell_cm, (k // self.cols + .5) * self.cell_cm)

    def walkable(self, p):
        return (0 <= p[0] < self.width and 0 <= p[1] < self.height and
                any(inside(p, poly) for poly in self.floor) and
                not any(inside(p, poly) for poly in self.block))

    def clear(self, a, b):
        def touches(poly):
            return any(intersects(a, b, c, d) for c, d in edges(poly))
        return (any(inside(a, poly) and inside(b, poly) and not touches(poly) for poly in self.floor)
                and not any(touches(poly) for poly in self.block))

    def hit(self, p):
        if not self.walkable(p):
            return None
        k = int(p[1] // self.cell_cm) * self.cols + int(p[0] // self.cell_cm)
        return k if k in self.targets and self.clear(p, self.center(k)) else None
