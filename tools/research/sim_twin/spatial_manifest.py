"""Pinned site-manifest/1 reader; 'ids' is a separate, explicit first-import operation."""
import argparse
import json
import math
from pathlib import Path, PurePosixPath, PureWindowsPath
import re

if __package__:
    from .legacy_layers import finite, geometry_view, magnetic_view, new_identity_table, require, sha
    from .office_receipt import verify_receipt
else:
    from legacy_layers import finite, geometry_view, magnetic_view, new_identity_table, require, sha
    from office_receipt import verify_receipt


def rotate(x, y, angle):
    c, s = math.cos(angle), math.sin(angle)
    return c*x - s*y, s*x + c*y


def map_vector_to_site(level, vx, vy, up):
    """Components retain their units (e.g. µT); no translation or length conversion."""
    return (*rotate(finite(vx), -finite(vy), level["xyYawRad"]), finite(up))


def site_vector_to_map(level, vx, vy, up):
    x, y = rotate(finite(vx), finite(vy), -level["xyYawRad"])
    return x, -y, finite(up)


def map_to_site(level, x_cm, y_cm, height_m=0):
    x, y, z = map_vector_to_site(level, finite(x_cm)/100, finite(y_cm)/100, height_m)
    dx, dy = level["xyOffsetM"]
    return x + dx, y + dy, z + level["zM"]


def site_to_map(level, x_m, y_m, z_m):
    dx, dy = level["xyOffsetM"]
    x, y, z = site_vector_to_map(level, x_m - dx, y_m - dy, z_m - level["zM"])
    return x*100, y*100, z


def _registration(t, point, inverse=False):
    a = (finite(t["aRefX"]), finite(t["aRefY"]))
    p = (finite(t["pRefX"]), finite(t["pRefY"]))
    phi = finite(t["phi"])
    if inverse:
        a, p, phi = p, a, -phi
    x, y = rotate(point[0]-a[0], point[1]-a[1], phi)
    return x+p[0], y+p[1]


def scan_to_site(level, ar_align, to_map, ar_xyz_m, ground_y_m):
    """Explicit, registered scan only. A composite's origin shift is already in toMap."""
    x, up, z = map(finite, ar_xyz_m)
    segment = _registration(ar_align, (x*100, z*100))
    return map_to_site(level, *_registration(to_map, segment), up - finite(ground_y_m))


def site_to_scan(level, ar_align, to_map, site_xyz_m, ground_y_m):
    x, y, h = site_to_map(level, *site_xyz_m)
    segment = _registration(to_map, (x, y), inverse=True)
    ax, az = _registration(ar_align, segment, inverse=True)
    return ax/100, h + finite(ground_y_m), az/100


def validate_level(level):
    require(type(level["ordinal"]) is int, "invalid floor ordinal")
    finite(level["zM"])
    finite(level["xyYawRad"])
    dx, dy = level["xyOffsetM"]
    finite(dx)
    finite(dy)
    # A mere inverse-of-itself test cannot detect a consistently mirrored registration.
    controls = level["controls"]
    require(len(controls) >= 3, "need three independent calibration points")
    points = []
    for row in controls:
        x, y = row["mapCm"]
        points.append((x, y))
        observed = map_to_site(level, x, y, finite(row["heightM"]))
        require(math.dist(observed, [finite(v) for v in row["siteM"]]) < .01,
                "wrong level, mirror or registration (control error >= 1 cm)")
    a, b = points[:2]
    require(any(abs((b[0]-a[0])*(y-a[1]) - (b[1]-a[1])*(x-a[0])) > 1
                for x, y in points[2:]), "collinear calibration points")


def index(rows, kind):
    require(isinstance(rows, list) and rows, f"empty {kind}")
    result = {}
    for row in rows:
        key = row["id"]
        require(isinstance(key, str) and key.strip() and key not in result, f"invalid/duplicate {kind} ID")
        result[key] = row
    return result


def pinned(root, ref, limit=64 << 20):
    uri = ref["uri"]
    require(isinstance(uri, str) and uri and not PureWindowsPath(uri).anchor and
            not any(c in uri for c in "\\:?#%") and ".." not in PurePosixPath(uri).parts,
            "expected confined relative URI")
    require(re.fullmatch("[0-9a-f]{64}", ref["sha256"]), "invalid sha256")
    p = (root / uri).resolve(strict=True)
    require(p.is_relative_to(root) and p.is_file() and p.stat().st_size <= limit, "invalid layer path/size")
    blob = p.read_bytes()
    require(sha(blob) == ref["sha256"], "payload digest mismatch")
    return blob


def read_manifest(path, *, only=None, receipt_pin=None, synthetic=False):
    """Return validated metadata + requested views and dependencies. Never writes a layer."""
    path = Path(path).resolve(strict=True)
    root = path.parent
    doc = json.loads(path.read_bytes())
    require(doc["schema"] == "site-manifest/1" and isinstance(doc["siteId"], str) and
            doc["siteId"].strip() and type(doc["revision"]) is int and doc["revision"] >= 1, "invalid manifest")
    frame = doc["frame"]
    require(isinstance(frame["id"], str) and frame["id"] and frame["unit"] == "m" and
            frame["axes"] == "right,planUp,up", "unsupported site frame/units")
    levels = index(doc["levels"], "level")
    for level in levels.values():
        validate_level(level)
    require(len({v["ordinal"] for v in levels.values()}) == len(levels), "duplicate floor ordinal")
    sources, layers = index(doc["sources"], "source"), index(doc["layers"], "layer")
    for s in sources.values():
        require(re.fullmatch("[0-9a-f]{64}", s["inputDigest"]) and all(isinstance(s.get(k), str)
                and s[k].strip() for k in ("kind", "builder")), "missing layer provenance")
    wanted = set(layers) if only is None else {only}
    require(wanted <= layers.keys(), "unknown requested layer")
    for l in layers.values():
        kind = l["kind"]
        require((kind, l["schema"]) in {("magnetic", "magnetic/1"), ("geometry", "geometry/1")}
                and type(l["version"]) is int and l["version"] > 0 and l["levelId"] in levels
                and l["frame"] == frame["id"] and re.fullmatch("[0-9a-f]{64}", l["sha256"]),
                "unsupported layer schema/version/level/frame")
        require(isinstance(l["sources"], list) and l["sources"] and set(l["sources"]) <= sources.keys(),
                "unresolved layer provenance")
        deps = l.get("requires", [])
        require(isinstance(deps, list) and len(deps) == int(kind == "magnetic"), "invalid dependencies")
        for dep in deps:
            g = layers.get(dep["id"], {})
            require(g.get("kind") == "geometry" and dep["sha256"] == g["sha256"] and
                    dep["bindingsSha256"] == g["bindings"]["sha256"] and
                    g["levelId"] == l["levelId"], "wrong geometry dependency")
            if l["id"] in wanted:
                wanted.add(dep["id"])

    views, maps, seen = {}, {}, set()
    for k in sorted(wanted, key=lambda key: layers[key]["kind"]):
        l = layers[k]
        level = levels[l["levelId"]]
        if l["kind"] == "geometry":
            maps[k] = pinned(root, l)
            bindings = json.loads(pinned(root, l["bindings"]))
            views[k] = geometry_view(maps[k], bindings, doc["siteId"], level)
            ids = set(bindings["ids"].values())
            require(seen.isdisjoint(ids), "feature ID used on multiple layers")
            seen.update(ids)
        else:
            dep, = l["requires"]
            origin, = [sources[s] for s in l["sources"] if sources[s]["kind"] in ("synthetic", "survey-set")]
            if origin["kind"] == "synthetic":
                require(synthetic and origin["mapId"] != "room_20261109_140938", "expected trusted toy fixture")
            else:
                require(receipt_pin and receipt_pin == origin["inputDigest"], "independent office receipt pin required")
                receipt = json.loads(pinned(root, dict(uri=origin["receiptUri"], sha256=receipt_pin), 16 << 10))
                verify_receipt(receipt, geometry_sha=dep["sha256"], package_sha=l["sha256"])
                require(origin["mapId"] == receipt["map_id"], "wrong receipt map")
            views[k] = magnetic_view(pinned(root, l), maps[dep["id"]], origin["mapId"], level["id"], dep)
    return doc, views


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    commands = cli.add_subparsers(dest="op", required=True)
    ids = commands.add_parser("ids", help="assign IDs once for a new private site/level")
    for field in ("map", "site", "level", "out"):
        ids.add_argument(field)
    read = commands.add_parser("check")
    read.add_argument("manifest")
    read.add_argument("--only", help="select a layer ID")
    read.add_argument("--receipt-pin")
    read.add_argument("--synthetic", action="store_true", help="allow explicitly trusted synthetic fixtures")
    args = cli.parse_args()
    if args.op == "ids":
        table = new_identity_table(Path(args.map).read_bytes(), args.site, args.level)
        with Path(args.out).open("x", encoding="utf-8") as f:
            json.dump(table, f, indent=2)
        print(f"bindings sha256={sha(Path(args.out).read_bytes())}")
    else:
        doc, views = read_manifest(args.manifest, only=args.only, receipt_pin=args.receipt_pin, synthetic=args.synthetic)
        print(f"{doc['siteId']} revision={doc['revision']}")
        for k, view in views.items():
            print(k, view["schema"], len(view.get("features", view.get("cells", []))))


if __name__ == "__main__":
    main()
