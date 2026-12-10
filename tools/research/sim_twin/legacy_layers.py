"""Read-only views of existing payloads. Positions in these views are level-local metres."""
import hashlib
import json
import math
import uuid

if __package__:
    from .simulate import decode_hpmp
else:
    from simulate import decode_hpmp


def require(ok, message):
    if not ok:
        raise ValueError(message)


def sha(blob):
    return hashlib.sha256(blob).hexdigest()


def finite(x):
    require(type(x) in (int, float) and math.isfinite(x), "expected finite number")
    return x


def map_root(blob):
    doc = json.loads(blob)
    if "data" in doc:
        doc = doc["data"]
        if isinstance(doc, str):
            doc = json.loads(doc)
    require(isinstance(doc, dict) and finite(doc["width"]) > 0 and finite(doc["height"]) > 0,
            "invalid legacy map")
    require("magField" not in doc, "standalone geometry required, not a prebuilt magnetic map")
    return doc


def xy(x, y):
    return [finite(x) / 100, -finite(y) / 100]


def ring(flat):
    require(len(flat) >= 6 and len(flat) % 2 == 0, "invalid polygon")
    pts = [xy(x, y) for x, y in zip(flat[::2], flat[1::2])]
    if pts[-1] == pts[0]:
        pts.pop()
    require(len(pts) >= 3 and abs(sum(a[0]*b[1] - a[1]*b[0]
            for a, b in zip(pts, pts[1:] + pts[:1]))) > 1e-12, "degenerate polygon")
    require(len(set(map(tuple, pts))) == len(pts), "repeated polygon vertex")
    edges = list(zip(pts, pts[1:] + pts[:1]))
    for i, (a, b) in enumerate(edges):
        for j in range(i + 2, len(edges)):
            if i == 0 and j == len(edges) - 1:
                continue
            c, d = edges[j]
            if all(max(min(a[k], b[k]), min(c[k], d[k])) <= min(max(a[k], b[k]), max(c[k], d[k]))
                   for k in (0, 1)):
                require(cross(a, b, c)*cross(a, b, d) > 0 or cross(c, d, a)*cross(c, d, b) > 0,
                        "self-intersecting polygon")
    return pts


def cross(a, b, p):
    return (b[0]-a[0])*(p[1]-a[1]) - (b[1]-a[1])*(p[0]-a[0])


def legacy_features(doc):
    """Pointers are *source locators within a byte-pinned snapshot*, never public IDs."""
    for key, kind in (("floorPolygons", "floor"), ("units", "room"),
                      ("obstaclePolygons", "obstacle"), ("connectors", "connector")):
        for i, obj in enumerate(doc.get(key, [])):
            data = {"outer": ring(obj["polygon"] if isinstance(obj, dict) else obj), "holes": []}
            if isinstance(obj, dict):
                data.update(category=obj.get("category"), legacyId=obj.get("id"))
            if kind == "connector":
                require(obj.get("ordinal", doc.get("ordinal")) == doc.get("ordinal"), "wrong connector level")
                data.update(xyM=xy(obj["x"], obj["y"]), targetRef=None)
            yield f"/{key}/{i}", dict(kind=kind, **data)

    lines = {"MapWall": "wall", "MapWindow": "window", "MapDoor": "door", "MapOpening": "opening"}
    footprints = {"MapShelf": "shelf", "MapTableFeature": "furniture", "Rect": "obstacle", "MapPillar": "pillar"}
    for i, obj in enumerate(doc.get("mapElementList", [])):
        t = obj["shapeType"]
        if t in lines or t in footprints:
            x, y, w, h = (finite(obj[k]) for k in ("x", "y", "width", "height"))
            require(w > 0 and h > 0, "invalid rectangle")
            a = math.radians(finite(obj.get("rotation", 0)))
            c, s = math.cos(a), math.sin(a)

            def point(dx, dy):
                return xy(x + c*dx - s*dy, y + s*dx + c*dy)

            if t in lines:
                f = {"kind": lines[t], "thicknessM": h / 100}
                f["ends" if t in ("MapDoor", "MapOpening") else "line"] = [point(-w/2, 0), point(w/2, 0)]
                if t in ("MapDoor", "MapOpening"):
                    # A scan opening is not proof of a traversable connection.
                    f.update(wallRef=None, connects=None)
            else:
                f = dict(kind=footprints[t], outer=[point(0, 0), point(w, 0), point(w, h), point(0, h)], holes=[])
            if obj.get("heightCm") is not None:
                f["heightM"] = finite(obj["heightCm"]) / 100
        elif t == "MapCross":
            p = obj["points"]
            require(len(p) == 4, "invalid corridor line")
            f = dict(kind="corridorLine", line=[xy(*p[:2]), xy(*p[2:])])
            if "lineWidth" in obj:
                f["widthM"] = finite(obj["lineWidth"]) / 100
        elif t in ("MapLabel", "MapConnector", "MapRoadPoint"):
            f = dict(kind={"MapLabel": "label", "MapConnector": "connectorSymbol",
                           "MapRoadPoint": "roadPoint"}[t], xyM=xy(obj["x"], obj["y"]))
        else:
            raise ValueError(f"unsupported legacy element: {t}")
        yield f"/mapElementList/{i}", f
    for i, obj in enumerate(doc.get("markPoints", [])):
        yield f"/markPoints/{i}", dict(kind="anchor", xyM=xy(obj["x"], obj["y"]),
                                       role="legacy-mark", accuracyM=None)


def new_identity_table(blob, site_id, level_id):
    """First import only. Re-scan correspondence must be reviewed, never guessed."""
    return {"schema": "feature-bindings/1", "siteId": site_id, "levelId": level_id,
            "mapSha256": sha(blob), "ids": {p: str(uuid.uuid4()) for p, _ in legacy_features(map_root(blob))}}


def geometry_view(blob, table, site_id, level):
    doc = map_root(blob)
    require((table["schema"], table["siteId"], table["levelId"], table["mapSha256"]) ==
            ("feature-bindings/1", site_id, level["id"], sha(blob)), "feature bindings for wrong map/site/level")
    require(doc.get("ordinal", level["ordinal"]) == level["ordinal"] and
            doc.get("frameId") == level.get("legacyFrameId"), "wrong legacy level/frame")
    ids = table["ids"]
    features = []
    for p, f in legacy_features(doc):
        require(p in ids and str(uuid.UUID(ids[p])) == ids[p], "missing or invalid stable ID")
        features.append(dict(id=ids[p], levelId=level["id"], sourcePointer=p, **f))
    require(len(set(ids.values())) == len(ids) == len(features), "duplicate or stale feature binding")
    by_id = {f["id"]: f for f in features}
    for door_id, link in table.get("reviewedDoors", {}).items():
        door = by_id.get(door_id, {})
        wall = by_id.get(link["wallRef"], {})
        spaces = link["connects"]
        require(door.get("kind") in ("opening", "door") and wall.get("kind") == "wall" and
                isinstance(spaces, list) and len(set(spaces)) == len(spaces) == 2 and
                all(s == "exterior" or by_id.get(s, {}).get("kind") == "room" for s in spaces),
                "invalid reviewed door references")
        a, b = wall["line"]
        length = math.dist(a, b)
        for p in door["ends"]:
            along = sum((p[k]-a[k])*(b[k]-a[k]) for k in (0, 1)) / length
            require(abs(cross(a, b, p))/length < .01 and -.01 < along < length+.01,
                    "reviewed door is not on its wall")
        door.update(wallRef=wall["id"], connects=spaces)
    registration = {k: doc[k] for k in ("frameId", "geometryVersion", "arAlign", "rotatedDeg",
                    "originOffsetCm", "scans") if k in doc}
    return dict(schema="geometry/1", levelId=level["id"], features=features, registration=registration)


def magnetic_view(blob, map_blob, map_id, level_id, geometry_ref):
    geom = decode_hpmp(blob, map_id)
    field = geom.pop("magField")
    require(geom == map_root(map_blob), "embedded HPMP geometry differs from pinned map")
    cell = field["cellCm"]
    cols, rows = math.ceil(geom["width"] / cell), math.ceil(geom["height"] / cell)
    require(cols*rows == len(field["cells"]), "ambiguous grid after float32 rounding")
    return dict(schema="magnetic/1", levelId=level_id, geometryRef=geometry_ref,
                grid=dict(originXYm=[0, 0], colDir=[1, 0], rowDir=[0, -1], cellM=cell / 100,
                          cols=cols, rows=rows),
                representation="invariants-v1", channels=["total", "vertical", "horizontal"], unit="uT",
                cells=[dict(k=k, mean=v, sigma=field["sigma"][k], state="unknown", support={"sessions": None})
                       for k, v in enumerate(field["cells"]) if v is not None])
